#!/usr/bin/env python3
import asyncio
import base64
import glob
import gzip
import hashlib
import json
import os
import py_compile
import random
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


_file_sha_cache: Dict[str, Tuple[int, int, str]] = {}


def _file_sha12(path: Path) -> str:
    try:
        st = path.stat()
        key = str(path)
        cached = _file_sha_cache.get(key)
        if cached and cached[0] == st.st_mtime_ns and cached[1] == st.st_size:
            return cached[2]
        digest = hashlib.sha256(path.read_bytes()).hexdigest()[:12]
        _file_sha_cache[key] = (st.st_mtime_ns, st.st_size, digest)
        return digest
    except Exception:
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
            "agent_sha": _file_sha12(Path(__file__).resolve()),
            "script_sha": _file_sha12(Path(GRE_SCRIPT) if Path(GRE_SCRIPT).is_file() else Path("/root/gre-tunnel.sh")),
            "rx_bytes_total": net_now[0],
            "tx_bytes_total": net_now[1],
        },
        cpu_now,
        (net_now[0], net_now[1], now),
    )


_unit_parse_cache: Dict[str, Tuple[int, int, Optional[Dict[str, Any]]]] = {}
_name_file_cache: Dict[str, Tuple[int, int, str]] = {}


def _read_tunnel_name(dev: str) -> str:
    nf = Path(f"/etc/gre-tunnel/names/{dev}.name")
    try:
        st = nf.stat()
        key = str(nf)
        cached = _name_file_cache.get(key)
        if cached and cached[0] == st.st_mtime_ns and cached[1] == st.st_size:
            return cached[2]
        val = nf.read_text(encoding="utf-8").strip()
        _name_file_cache[key] = (st.st_mtime_ns, st.st_size, val)
        return val
    except Exception:
        return ""


def _parse_unit(path: str) -> Optional[Dict[str, Any]]:
    try:
        st = os.stat(path)
        cached = _unit_parse_cache.get(path)
        if cached and cached[0] == st.st_mtime_ns and cached[1] == st.st_size:
            return cached[2]
    except Exception:
        _unit_parse_cache.pop(path, None)
        return None
    parsed = _parse_unit_uncached(path)
    _unit_parse_cache[path] = (st.st_mtime_ns, st.st_size, parsed)
    return parsed


def _parse_unit_uncached(path: str) -> Optional[Dict[str, Any]]:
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
        t_name = _read_tunnel_name(dev)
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


def _http_get_bytes(url: str, timeout: int = 30, extra_headers: Optional[Dict[str, str]] = None) -> bytes:
    headers = {"Cache-Control": "no-cache", "Accept-Encoding": "gzip", "User-Agent": "gre-agent"}
    if extra_headers:
        headers.update(extra_headers)
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read()
        if (resp.headers.get("Content-Encoding") or "").lower() == "gzip":
            raw = gzip.decompress(raw)
        return raw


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
            data = _http_get_bytes(f"{panel_url}/dl/gre-tunnel.sh", timeout=30)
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
        data = _http_get_bytes(f"{panel_url}/dl/gre-agent.py", timeout=25)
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


_iperf_caps: Optional[Dict[str, bool]] = None


def _get_iperf_caps() -> Dict[str, bool]:
    global _iperf_caps
    if _iperf_caps is not None:
        return _iperf_caps
    caps = {"bind_dev": False, "json": False, "omit": False, "zerocopy": False}
    try:
        hp = subprocess.run(["iperf3", "--help"], capture_output=True, text=True, timeout=4)
        htxt = (hp.stdout or "") + (hp.stderr or "")
        caps["bind_dev"] = "--bind-dev" in htxt
        caps["json"] = "--json" in htxt or "-J," in htxt
        caps["omit"] = "--omit" in htxt or "-O," in htxt
        caps["zerocopy"] = "--zerocopy" in htxt or "-Z," in htxt
    except Exception:
        pass
    _iperf_caps = caps
    return caps


def _read_dev_mtu(dev: str) -> str:
    try:
        return Path(f"/sys/class/net/{dev}/mtu").read_text(encoding="utf-8").strip()
    except Exception:
        return "-"


def _quick_ping_jitter(dev: str, peer_ip: str, count: int = 8, interval: str = "0.1") -> Dict[str, Any]:
    """Fast ICMP burst probe returning min/avg/max RTT, jitter (mdev), loss%, and stability."""
    out = ""
    rc = 1
    try:
        res = subprocess.run(
            ["ping", "-4", "-n", "-q", "-I", dev, "-i", interval, "-c", str(count), "-W", "1", peer_ip],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=max(4, int(count * float(interval) + 3)),
        )
        rc = res.returncode
        out = (res.stdout or "") + "\n" + (res.stderr or "")
    except Exception:
        pass

    loss = 100.0
    m_loss = re.search(r"([0-9]+(?:\.[0-9]+)?)%\s+packet\s+loss", out)
    if m_loss:
        loss = float(m_loss.group(1))

    min_ms = avg_ms = max_ms = mdev_ms = None
    m_rtt = re.search(r"=\s*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)\s*ms", out)
    if m_rtt:
        min_ms = round(float(m_rtt.group(1)), 1)
        avg_ms = round(float(m_rtt.group(2)), 1)
        max_ms = round(float(m_rtt.group(3)), 1)
        mdev_ms = round(float(m_rtt.group(4)), 1)

    if avg_ms is None:
        stability = "Unreachable"
    elif loss == 0 and (mdev_ms or 0) < 5:
        stability = "Excellent"
    elif loss == 0 and (mdev_ms or 0) < 15:
        stability = "Good"
    elif loss < 5 and (mdev_ms or 0) < 40:
        stability = "Fair"
    else:
        stability = "Unstable"

    return {
        "ok": rc == 0 and avg_ms is not None,
        "loss": loss,
        "min_ms": min_ms,
        "avg_ms": avg_ms,
        "max_ms": max_ms,
        "mdev_ms": mdev_ms,
        "stability": stability,
        "count": count,
        "raw": out.strip(),
    }


def run_jitter_test(pn: str) -> Tuple[bool, str]:
    """Fast 15-packet burst jitter & latency probe (~2 seconds)."""
    tunnels = list_tunnels()
    t = next((x for x in tunnels if str(x.get("num")) == str(pn)), None)
    if not t:
        return False, f"Tunnel #{pn} not found on this server."
    if t.get("state") != "Connected" or not t.get("local_in") or not t.get("peer_in"):
        return False, f"Tunnel #{pn} is not connected."
    dev, local_ip, peer_ip = t["dev"], t["local_in"], t["peer_in"]
    mtu = _read_dev_mtu(dev)
    pj = _quick_ping_jitter(dev, peer_ip, count=15, interval="0.12")
    if not pj["ok"]:
        return False, f"Jitter & burst test | {local_ip} -> {peer_ip}\nNo replies from {peer_ip} ({pj['loss']:.0f}% loss)."
    loss_str = f"{int(pj['loss'])}" if pj["loss"] == int(pj["loss"]) else f"{pj['loss']:.1f}"
    return True, (
        f"Jitter & burst test | {local_ip} -> {peer_ip} (15 packets, 0.12s interval)\n"
        f"  Packet loss : {loss_str}%\n"
        f"  Latency     : min {pj['min_ms']} ms / avg {pj['avg_ms']} ms / max {pj['max_ms']} ms\n"
        f"  Jitter      : {pj['mdev_ms']} ms (mdev)\n"
        f"  Stability   : {pj['stability']}\n"
        f"  MTU         : {mtu} bytes"
    )


def start_speed_listener(pn: str) -> Tuple[bool, str]:
    """Ensure iperf3 is installed and a non-blocking speed listener is running on port 5202."""
    tunnels = list_tunnels()
    t = next((x for x in tunnels if str(x.get("num")) == str(pn)), None)
    if not t:
        return False, f"Tunnel #{pn} not found on this server."
    if t.get("state") != "Connected" or not t.get("local_in"):
        return False, f"Tunnel #{pn} is not connected."

    dev = t["dev"]
    local_ip = t["local_in"]
    svc = "gre-speed-tunnel.service" if pn == "legacy" else f"gre-speed-iran{pn}.service"

    # Fast-path: check if already listening before doing anything else
    try:
        ss_out = subprocess.check_output(["ss", "-H", "-lnt", "sport = :5202"], text=True, timeout=2)
        if local_ip in ss_out or "0.0.0.0:5202" in ss_out or "*:5202" in ss_out:
            return True, f"Speed listener already running on {local_ip}:5202."
    except Exception:
        pass

    if not shutil.which("iperf3"):
        if not shutil.which("apt-get"):
            return False, "iperf3 is not installed and apt-get is unavailable."
        res = subprocess.run(
            ["bash", "-c", "DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iperf3"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=60,
        )
        if res.returncode != 0 or not shutil.which("iperf3"):
            err = (res.stderr or res.stdout or "apt-get install iperf3 failed").strip()
            return False, f"Could not install iperf3: {err[:200]}"

    chk = subprocess.run(
        ["systemctl", "is-active", "--quiet", svc],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if chk.returncode == 0:
        return True, f"Automatic speed listener is active on {local_ip}:5202."

    caps = _get_iperf_caps()
    cmd = ["timeout", "-k", "2", "60", "iperf3", "-s", "-B", local_ip, "-p", "5202"]
    if caps["bind_dev"]:
        cmd += ["--bind-dev", dev]

    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        time.sleep(0.15)
        if proc.poll() is not None:
            return False, f"iperf3 listener exited immediately (code {proc.returncode})."
        return True, f"Speed listener started on {local_ip}:5202 (60s window)."
    except Exception as e:
        return False, f"Failed to start iperf3 listener: {e}"


def _parse_iperf_json(raw: str, is_reverse: bool) -> Optional[Dict[str, Any]]:
    try:
        data = json.loads(raw)
    except Exception:
        return None
    if data.get("error"):
        return {"error": str(data["error"])}
    end = data.get("end") or {}
    rec = end.get("sum_received") or {}
    snd = end.get("sum_sent") or {}
    summary = rec if (rec.get("bits_per_second") is not None) else snd
    avg_mbps = round(float(summary.get("bits_per_second", 0.0)) / 1e6, 1)
    transferred_mb = round(float(summary.get("bytes", 0.0)) / (1024 * 1024), 1)
    retrans = snd.get("retransmits")
    if retrans is None:
        retrans = rec.get("retransmits")
    samples: List[float] = []
    for iv in data.get("intervals") or []:
        s = iv.get("sum") or {}
        if s.get("omitted"):
            continue
        bps = s.get("bits_per_second")
        if bps is not None:
            samples.append(round(float(bps) / 1e6, 1))
    peak_mbps = round(max(samples), 1) if samples else avg_mbps
    return {
        "avg_mbps": avg_mbps,
        "peak_mbps": peak_mbps,
        "transferred_mb": transferred_mb,
        "retransmits": int(retrans) if retrans is not None else None,
        "samples": samples,
    }


def _parse_iperf_mbps(out: str) -> str:
    sum_val = ""
    last_val = ""
    for line in (out or "").splitlines():
        if "receiver" in line:
            parts = line.split()
            if len(parts) >= 3:
                val = parts[-3]
                if "[SUM]" in line:
                    sum_val = val
                last_val = val
    return sum_val or last_val or "?"


def _run_one_iperf(base_cmd: List[str], extra: List[str], use_json: bool, timeout_s: int = 12) -> Tuple[bool, Optional[Dict[str, Any]], str]:
    cmd = base_cmd + (["-J"] if use_json else ["-f", "m"]) + extra
    try:
        res = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout_s)
    except subprocess.TimeoutExpired:
        return False, None, "iperf3 timed out."
    if use_json:
        parsed = _parse_iperf_json(res.stdout or "", "-R" in extra)
        if parsed and "error" in parsed:
            return False, None, parsed["error"]
        if res.returncode == 0 and parsed:
            return True, parsed, ""
    if res.returncode != 0:
        err = (res.stderr or res.stdout or "iperf3 failed").strip()
        return False, None, err[:400]
    val = _parse_iperf_mbps(res.stdout or "")
    try:
        num = round(float(val), 1)
    except Exception:
        num = 0.0
    return True, {"avg_mbps": num, "peak_mbps": num, "transferred_mb": 0.0, "retransmits": None, "samples": []}, ""


def run_speed_test(pn: str, duration: int = 4, streams: int = 24, omit: int = 1) -> Tuple[bool, str]:
    """Run a fast (~7s) detailed bidirectional iperf3 + ping/jitter test over the tunnel."""
    t0 = time.monotonic()
    tunnels = list_tunnels()
    t = next((x for x in tunnels if str(x.get("num")) == str(pn)), None)
    if not t:
        return False, f"Tunnel #{pn} not found on this server."
    if t.get("state") != "Connected" or not t.get("local_in") or not t.get("peer_in"):
        return False, f"Tunnel #{pn} is not connected."

    dev = t["dev"]
    local_ip = t["local_in"]
    peer_ip = t["peer_in"]
    mtu = _read_dev_mtu(dev)

    if not shutil.which("iperf3"):
        if not shutil.which("apt-get"):
            return False, "iperf3 is not installed on this server."
        try:
            res = subprocess.run(
                ["bash", "-c", "DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iperf3"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=35,
            )
            if res.returncode != 0 or not shutil.which("iperf3"):
                return False, f"Could not install iperf3: {(res.stderr or res.stdout).strip()[:200]}"
        except subprocess.TimeoutExpired:
            return False, "Timed out installing iperf3 on this server."

    # 1. Fast unloaded Ping & Jitter burst (~0.8s)
    pj = _quick_ping_jitter(dev, peer_ip, count=8, interval="0.1")

    # 2. Max-throughput Download + Upload: 24 parallel streams, 1s slow-start omit, 4s measure (~11-12s total)
    caps = _get_iperf_caps()
    bind_args = ["--bind-dev", dev] if caps["bind_dev"] else []
    dur = max(2, min(int(duration or 4), 15))
    par = max(1, min(int(streams or 24), 32))
    omit_args = ["-O", str(int(omit))] if (caps["omit"] and int(omit or 0) > 0) else []
    zc_args = ["-Z"] if caps["zerocopy"] else []
    base_cmd = [
        "iperf3", "-c", peer_ip, "-B", local_ip,
    ] + bind_args + [
        "-p", "5202", "--connect-timeout", "2500", "-P", str(par),
    ] + omit_args + ["-t", str(dur)]

    dl_ok, dl, dl_err = _run_one_iperf(base_cmd, ["-R"], caps["json"], timeout_s=18)
    if not dl_ok or not dl:
        return False, f"Download test failed ({peer_ip}:5202):\n{dl_err}"

    ul_ok, ul, ul_err = _run_one_iperf(base_cmd + zc_args, [], caps["json"], timeout_s=18)
    elapsed = round(time.monotonic() - t0, 1)

    def _fmt_dir(d: Dict[str, Any]) -> str:
        extras = []
        if d.get("peak_mbps"):
            extras.append(f"Peak {d['peak_mbps']} Mbps")
        if d.get("transferred_mb"):
            extras.append(f"{d['transferred_mb']} MB")
        if d.get("retransmits") is not None:
            extras.append(f"Retr {d['retransmits']}")
        tail = f" ({' | '.join(extras)})" if extras else ""
        return f"{d['avg_mbps']} Mbits/sec{tail}"

    lines = [
        f"Speed Test | {local_ip} <-> {peer_ip} ({par} streams, {dur}s" + (f" + {omit}s warmup" if omit_args else "") + f", {elapsed}s total)",
        f"  Download    : {_fmt_dir(dl)}",
    ]
    if ul_ok and ul:
        lines.append(f"  Upload      : {_fmt_dir(ul)}")
    else:
        lines.append(f"  Upload      : Failed ({ul_err[:120]})")

    loss_str = f"{int(pj['loss'])}" if pj["loss"] == int(pj["loss"]) else f"{pj['loss']:.1f}"
    if pj["ok"]:
        lines.append(f"  Ping        : min {pj['min_ms']} ms / avg {pj['avg_ms']} ms / max {pj['max_ms']} ms")
        lines.append(f"  Jitter      : {pj['mdev_ms']} ms (mdev)")
    else:
        lines.append("  Ping        : No reply")
        lines.append("  Jitter      : -")
    lines.append(f"  Packet loss : {loss_str}%")
    lines.append(f"  Stability   : {pj['stability']}")
    lines.append(f"  MTU         : {mtu} bytes")
    if dl.get("samples"):
        lines.append(f"  DL Samples  : {', '.join(str(x) for x in dl['samples'])}")
    if ul_ok and ul and ul.get("samples"):
        lines.append(f"  UL Samples  : {', '.join(str(x) for x in ul['samples'])}")

    return (ul_ok), "\n".join(lines)


def manage_traffic_limit(pn: str, op: str, period: str = "monthly", direction: str = "both", limit_gib: str = "") -> Tuple[bool, str]:
    """Read, set, reset, or remove /var/lib/gre-tunnel/traffic/{dev}.limit compatible with gre-tunnel.sh."""
    tunnels = list_tunnels()
    t = next((x for x in tunnels if str(x.get("num")) == str(pn)), None)
    if not t:
        return False, f"Tunnel #{pn} not found on this server."
    dev = t["dev"]
    tdir = Path("/var/lib/gre-tunnel/traffic")
    lfile = tdir / f"{dev}.limit"

    def _read_cur_bytes() -> Tuple[int, int]:
        try:
            rx = int(Path(f"/sys/class/net/{dev}/statistics/rx_bytes").read_text(encoding="utf-8").strip())
            tx = int(Path(f"/sys/class/net/{dev}/statistics/tx_bytes").read_text(encoding="utf-8").strip())
            return rx, tx
        except Exception:
            return 0, 0

    def _fmt_status() -> str:
        if not lfile.is_file():
            return "No traffic limit set."
        parts = lfile.read_text(encoding="utf-8").strip().split()
        if len(parts) != 6:
            return f"Invalid limit file: {' '.join(parts)}"
        per, dr, cap_b, epoch, b_rx, b_tx = parts[0], parts[1], int(parts[2]), parts[3], int(parts[4]), int(parts[5])
        rx, tx = _read_cur_bytes()
        d_rx = max(0, rx - b_rx)
        d_tx = max(0, tx - b_tx)
        used = d_rx if dr == "rx" else (d_tx if dr == "tx" else d_rx + d_tx)
        cap_gib = cap_b / (1024 ** 3)
        used_gib = used / (1024 ** 3)
        pct = min(100.0, (used * 100.0 / cap_b)) if cap_b > 0 else 0.0
        state_lbl = "Reached" if used >= cap_b else "Active"
        return (
            f"Limit Status : {state_lbl}\n"
            f"Period       : {per}\n"
            f"Direction    : {dr.upper()}\n"
            f"Usage        : {used_gib:.3f} / {cap_gib:.3f} GiB ({pct:.1f}%)\n"
            f"Epoch        : {epoch}"
        )

    if op == "get":
        return True, _fmt_status()

    if op == "remove":
        if lfile.is_file():
            lfile.unlink(missing_ok=True)
            return True, f"Removed traffic limit on {dev}."
        return True, f"No traffic limit was set on {dev}."

    if op == "reset":
        if not lfile.is_file():
            return False, f"No traffic limit is set on {dev}."
        parts = lfile.read_text(encoding="utf-8").strip().split()
        if len(parts) != 6:
            return False, "Saved traffic limit is invalid; set a new one."
        rx, tx = _read_cur_bytes()
        now_ep = time.strftime("%Y-%m-%d") if parts[0] == "daily" else (time.strftime("%Y-%m") if parts[0] == "monthly" else "manual")
        lfile.write_text(f"{parts[0]} {parts[1]} {parts[2]} {now_ep} {rx} {tx}\n", encoding="utf-8")
        return True, f"Reset traffic limit usage on {dev}.\n" + _fmt_status()

    if op == "set":
        if period not in ("daily", "monthly", "manual"):
            return False, "Period must be daily, monthly, or manual."
        if direction not in ("both", "rx", "tx"):
            return False, "Direction must be both, rx, or tx."
        try:
            gib = float(limit_gib)
            if gib <= 0 or gib > 999999:
                raise ValueError()
        except Exception:
            return False, "Enter a valid limit in GiB (e.g. 500 or 1000)."
        cap_bytes = max(1, int(round(gib * (1024 ** 3))))
        tdir.mkdir(parents=True, exist_ok=True)
        rx, tx = _read_cur_bytes()
        now_ep = time.strftime("%Y-%m-%d") if period == "daily" else (time.strftime("%Y-%m") if period == "monthly" else "manual")
        lfile.write_text(f"{period} {direction} {cap_bytes} {now_ep} {rx} {tx}\n", encoding="utf-8")
        return True, f"Saved traffic limit on {dev}.\n" + _fmt_status()

    return False, f"Unknown traffic limit op: {op}"


def run_gre_cmd(args: List[str], timeout: int = 60) -> Tuple[bool, str]:
    script = GRE_SCRIPT if Path(GRE_SCRIPT).is_file() else "/root/gre-tunnel.sh"
    try:
        res = subprocess.run(
            ["bash", script] + args,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            env={**os.environ, "TERM": "xterm", "NO_COLOR": "1", "LC_ALL": "C", "DEBIAN_FRONTEND": "noninteractive", "NEEDRESTART_MODE": "a", "UCF_FORCE_CONFOLD": "1"},
        )
        out = ((res.stdout or "") + ("\n" + res.stderr if res.stderr else "")).strip()
        return res.returncode == 0, out
    except subprocess.TimeoutExpired:
        return False, f"Timed out after {timeout}s."
    except Exception as e:
        return False, str(e)


def exec_shell_cmd(command: str, timeout: int = 25) -> Tuple[bool, str]:
    cmd = (command or "").strip()
    if not cmd:
        return False, "Command is empty."
    if len(cmd) > 1000:
        return False, "Command too long (max 1000 chars)."
    try:
        res = subprocess.run(
            ["bash", "-lc", cmd],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=max(3, min(int(timeout), 30)),
            env={**os.environ, "TERM": "xterm", "NO_COLOR": "1", "LC_ALL": "C"},
        )
        out = ((res.stdout or "") + ("\n" + res.stderr if res.stderr else "")).strip()
        if len(out) > 16000:
            out = out[:16000] + "\n... (output truncated)"
        return res.returncode == 0, out or ("Done (no output)." if res.returncode == 0 else f"Exited with code {res.returncode}")
    except subprocess.TimeoutExpired:
        return False, f"Command timed out after {timeout}s."
    except Exception as e:
        return False, str(e)


_ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]|\r")


def _clean_script_out(text: str) -> str:
    return _ANSI_RE.sub("", text or "")


def run_media_ip_check(region_choice: str = "6") -> Tuple[bool, str]:
    """Run lmc999 RegionRestrictionCheck non-interactively (IPv4, English, auto-send choice 6)."""
    url = "https://raw.githubusercontent.com/lmc999/RegionRestrictionCheck/b6d4a6f9a87fc6eae6d3e62d0092ececcec8e844/check.sh"
    digest = "9c0ec7f81a39743c91df9636924f7b308b96fbc038b84b95040d6eb48f8da8cd"
    work = Path(f"/var/tmp/gre-media-{secrets.token_hex(4)}")
    try:
        work.mkdir(parents=True, exist_ok=True)
        script = work / "check.sh"
        data = _http_get_bytes(url, timeout=30)
        if hashlib.sha256(data).hexdigest() != digest:
            return False, "Media IP Check script checksum mismatch."
        script.write_bytes(data)
        os.chmod(script, 0o755)
        env = {**os.environ, "TERM": "xterm", "LC_ALL": "C", "LANG": "C", "NO_COLOR": "1"}
        res = subprocess.run(
            ["bash", str(script), "-E", "en", "-M", "4"],
            input=f"{region_choice}\n\n",
            capture_output=True,
            text=True,
            timeout=120,
            cwd=str(work),
            env=env,
        )
        raw = _clean_script_out((res.stdout or "") + "\n" + (res.stderr or ""))
        lines: List[str] = []
        skip_pats = (
            "TERM environment variable",
            "Supporting OS",
            "Github Repository",
            "Telegram Discussion",
            "Please enter",
            "Choosing:",
            "Check finished",
            "** Checking",
            "** Test Starts At",
            "** Version",
            "Input Number [",
            "Media Unlock Test",
        )
        for ln in raw.splitlines():
            s = ln.strip()
            if not s or set(s) <= {"=", "-", "*", " "}:
                continue
            if any(p in s for p in skip_pats):
                continue
            if re.match(r"^\[\d+\]\s", s):
                continue
            lines.append(s)
        cleaned = "\n".join(lines).strip() or raw.strip()
        ok = bool(cleaned) and ("Yes" in cleaned or "No" in cleaned or ":" in cleaned)
        return ok, cleaned[:14000]
    except subprocess.TimeoutExpired:
        return False, "Media IP Check timed out after 120s."
    except Exception as e:
        return False, f"Media IP Check error: {e}"
    finally:
        shutil.rmtree(work, ignore_errors=True)


def run_fast_benchmark() -> Tuple[bool, str]:
    """Run Bench.sh (System Info + Disk I/O + ONLY the first nearest Speedtest result)."""
    urls = [
        "https://bench.sh/",
        "https://raw.githubusercontent.com/teddysun/across/master/bench.sh",
    ]
    work = Path(f"/var/tmp/gre-bench-{secrets.token_hex(4)}")
    try:
        work.mkdir(parents=True, exist_ok=True)
        script = work / "bench.sh"
        data = b""
        last_err = ""
        for u in urls:
            try:
                # bench.sh requires a curl/wget User-Agent; otherwise it returns an HTML page
                cand = _http_get_bytes(u, timeout=30, extra_headers={"User-Agent": "curl/8.5.0"})
                if b"speed_test" in cand and (b"io_test" in cand or b"#!/usr/bin/env bash" in cand):
                    data = cand
                    break
                last_err = f"Non-script response from {u}"
            except Exception as exc:
                last_err = str(exc)
        if not data:
            return False, f"Could not download bench.sh ({last_err})."

        txt = data.decode("utf-8", errors="replace")
        # Keep ONLY the first speed_test (nearest Speedtest.net server); drop all extra remote nodes
        patched_lines: List[str] = []
        for ln in txt.splitlines():
            if re.match(r"^\s*speed_test\s+['\"]\d+['\"]", ln):
                continue
            patched_lines.append(ln)
        script.write_text("\n".join(patched_lines) + "\n", encoding="utf-8")
        os.chmod(script, 0o755)
        env = {**os.environ, "TERM": "xterm", "LC_ALL": "C", "LANG": "C", "NO_COLOR": "1"}
        res = subprocess.run(
            ["bash", str(script)],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=120,
            cwd=str(work),
            env=env,
        )
        raw = _clean_script_out((res.stdout or "") + "\n" + (res.stderr or ""))
        lines: List[str] = []
        for ln in raw.splitlines():
            s = ln.rstrip()
            if not s.strip() or set(s.strip()) <= {"-", "="}:
                continue
            if "A Bench.sh Script By Teddysun" in s or "Usage:" in s or "TERM environment variable" in s:
                continue
            lines.append(s.strip())
        cleaned = "\n".join(lines).strip() or raw.strip()
        ok = (res.returncode == 0) and bool(cleaned)
        return ok, cleaned[:14000]
    except subprocess.TimeoutExpired:
        return False, "Bench.sh timed out after 120s."
    except Exception as e:
        return False, f"Bench.sh error: {e}"
    finally:
        shutil.rmtree(work, ignore_errors=True)


def run_os_update() -> Tuple[bool, str]:
    """Run a clean non-interactive apt-get update, upgrade, autoremove & autoclean."""
    if not shutil.which("apt-get"):
        return run_gre_cmd(["update-server"], timeout=300)
    env = {
        **os.environ,
        "TERM": "xterm",
        "LC_ALL": "C",
        "LANG": "C",
        "NO_COLOR": "1",
        "DEBIAN_FRONTEND": "noninteractive",
        "NEEDRESTART_MODE": "a",
        "UCF_FORCE_CONFOLD": "1",
    }
    dpkg_opts = ["-o", "Dpkg::Options::=--force-confdef", "-o", "Dpkg::Options::=--force-confold"]
    steps = [
        ("apt-get update", ["apt-get", "-qq", "update"]),
        ("apt-get upgrade", ["apt-get", "-y", "-q"] + dpkg_opts + ["upgrade"]),
        ("apt-get autoremove", ["apt-get", "-y", "-q", "autoremove"]),
        ("apt-get autoclean", ["apt-get", "-y", "-q", "autoclean"]),
    ]
    upgraded = newly_installed = removed = not_upgraded = 0
    try:
        for label, cmd in steps:
            res = subprocess.run(
                cmd,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=240,
                env=env,
            )
            combined = _clean_script_out((res.stdout or "") + "\n" + (res.stderr or ""))
            if res.returncode != 0:
                err_lines = [ln.strip() for ln in combined.splitlines() if ln.strip()][-12:]
                return False, f"{label} failed:\n" + "\n".join(err_lines)
            for m in re.finditer(
                r"(\d+)\s+upgraded,\s+(\d+)\s+newly installed,\s+(\d+)\s+to remove\s+and\s+(\d+)\s+not upgraded",
                combined,
            ):
                u, ni, rm, nu = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4))
                if label == "apt-get upgrade":
                    upgraded, newly_installed, not_upgraded = u, ni, nu
                elif label == "apt-get autoremove":
                    removed += rm
                else:
                    removed += rm

        reboot_req = Path("/var/run/reboot-required").is_file()
        kernel = ""
        try:
            kernel = subprocess.check_output(["uname", "-r"], text=True, timeout=3).strip()
        except Exception:
            pass
        lines = [
            f"Upgraded        : {upgraded} package(s)",
            f"Newly Installed : {newly_installed} package(s)",
            f"Removed         : {removed} package(s)",
            f"Held / Kept Back: {not_upgraded} package(s)",
            f"Running Kernel  : {kernel or '-'}",
            f"Reboot Required : {'Yes (run Safe Reboot when ready)' if reboot_req else 'No'}",
            "Server update complete.",
        ]
        return True, "\n".join(lines)
    except subprocess.TimeoutExpired:
        return False, "OS Update timed out after 240s."
    except Exception as e:
        return False, f"OS Update error: {e}"


def change_system_password(username: str, new_password: str) -> Tuple[bool, str]:
    user = (username or "root").strip()
    pw = new_password or ""
    if not re.match(r"^[a-z_][a-z0-9_-]{0,31}$", user):
        return False, "Invalid Linux username."
    if len(pw) < 6 or len(pw) > 128 or "\n" in pw or "\r" in pw:
        return False, "Password must be 6-128 characters with no line breaks."
    if not shutil.which("chpasswd"):
        return False, "chpasswd utility is not available on this server."
    try:
        res = subprocess.run(
            ["chpasswd"],
            input=f"{user}:{pw}\n",
            capture_output=True,
            text=True,
            timeout=15,
        )
        if res.returncode == 0:
            return True, f"Password updated successfully for user '{user}'."
        err = (res.stderr or res.stdout or "chpasswd failed").strip()
        return False, err[:240]
    except Exception as e:
        return False, str(e)


def get_port_stats() -> Tuple[bool, str, Dict[str, Any]]:
    """Collect nftables byte/packet counters and active conntrack connection counts per forwarded port."""
    stats: Dict[str, Dict[str, Any]] = {}

    def _entry(proto: str, port: str) -> Dict[str, Any]:
        k = f"{proto.lower()}:{port}"
        if k not in stats:
            stats[k] = {"proto": proto.lower(), "port": str(port), "bytes": 0, "packets": 0, "conns": 0}
        return stats[k]

    # 1. Parse nftables counters on DNAT/forward rules
    if shutil.which("nft"):
        try:
            res = subprocess.run(["nft", "list", "ruleset"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=6)
            if res.returncode == 0:
                for line in (res.stdout or "").splitlines():
                    if "dnat" not in line and "dport" not in line:
                        continue
                    m_p = re.search(r"\b(tcp|udp)\s+dport\s+\{?\s*([0-9,\s-]+?)\s*\}?", line)
                    m_c = re.search(r"counter\s+packets\s+(\d+)\s+bytes\s+(\d+)", line)
                    if m_p and m_c:
                        proto = m_p.group(1).lower()
                        pkts, bts = int(m_c.group(1)), int(m_c.group(2))
                        for tok in re.split(r"[,\s]+", m_p.group(2).strip()):
                            if tok:
                                e = _entry(proto, tok)
                                e["packets"] += pkts
                                e["bytes"] += bts
        except Exception:
            pass

    # 2. Parse active connections from conntrack or /proc/net/nf_conntrack
    ct_text = ""
    if shutil.which("conntrack"):
        try:
            r2 = subprocess.run(["conntrack", "-L", "-n"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
            if r2.returncode == 0:
                ct_text = r2.stdout or ""
        except Exception:
            pass
    if not ct_text and Path("/proc/net/nf_conntrack").is_file():
        try:
            ct_text = Path("/proc/net/nf_conntrack").read_text(encoding="utf-8", errors="ignore")[:500000]
        except Exception:
            pass
    if ct_text:
        for line in ct_text.splitlines():
            m_proto = re.search(r"\b(tcp|udp)\b", line)
            m_dp = re.search(r"\bdport=(\d+)\b", line)
            if m_proto and m_dp:
                e = _entry(m_proto.group(1), m_dp.group(1))
                e["conns"] += 1

    return True, f"Collected stats for {len(stats)} port(s).", {"stats": stats}



def run_tunnel_perf_pack() -> Tuple[bool, str]:
    """
    Zero-downtime Linux Tunnel Performance Pack:
    - Live sysctl tuning + persistence (/etc/sysctl.d/99-gre-perf.conf):
      BBR+fq, NAPI backlog/budget, tcp_mtu_probing=1, loose rp_filter=2,
      16 MiB balanced TCP buffers, conntrack max & timeouts.
    - Multi-core RPS / RFS packet steering on physical NIC & tunnel interfaces.
    - Atomic tc qdisc replace (fq on outer NIC, cake or fq_codel on tunnels).
    - Isolated additive nftables table (inet gre_perf_mss) for TCP SYN MSS clamping.
    Never restarts tunnels, never flushes existing firewall rules.
    """
    results: List[str] = []
    ok_steps = 0
    total_steps = 0

    def _default_nic() -> str:
        try:
            out = subprocess.check_output(["ip", "-4", "route", "show", "default"], text=True, timeout=3)
            m = re.search(r"\bdev\s+(\S+)", out)
            if m:
                return m.group(1)
        except Exception:
            pass
        return ""

    # 1. Sysctl live tuning & persistence
    total_steps += 1
    try:
        subprocess.run(["modprobe", "tcp_bbr"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=4)
    except Exception:
        pass
    avail_cc = ""
    try:
        avail_cc = Path("/proc/sys/net/ipv4/tcp_available_congestion_control").read_text(encoding="utf-8")
    except Exception:
        pass

    sysctls: List[Tuple[str, str]] = [
        ("net.core.default_qdisc", "fq"),
        ("net.core.netdev_max_backlog", "16384"),
        ("net.core.netdev_budget", "600"),
        ("net.core.netdev_budget_usecs", "8000"),
        ("net.ipv4.tcp_mtu_probing", "1"),
        ("net.ipv4.conf.all.rp_filter", "2"),
        ("net.ipv4.conf.default.rp_filter", "2"),
        ("net.core.rmem_max", "16777216"),
        ("net.core.wmem_max", "16777216"),
        ("net.ipv4.tcp_rmem", "4096 87380 16777216"),
        ("net.ipv4.tcp_wmem", "4096 65536 16777216"),
    ]
    if "bbr" in avail_cc.split():
        sysctls.append(("net.ipv4.tcp_congestion_control", "bbr"))

    # Conntrack tuning (only if conntrack is loaded on this kernel)
    ct_max_p = Path("/proc/sys/net/netfilter/nf_conntrack_max")
    if ct_max_p.is_file():
        cur_max = 0
        try:
            cur_max = int(ct_max_p.read_text(encoding="utf-8").strip())
        except Exception:
            pass
        target_max = max(262144, cur_max)
        sysctls.extend([
            ("net.netfilter.nf_conntrack_max", str(target_max)),
            ("net.netfilter.nf_conntrack_tcp_timeout_time_wait", "30"),
            ("net.netfilter.nf_conntrack_udp_timeout", "30"),
            ("net.netfilter.nf_conntrack_udp_timeout_stream", "90"),
        ])

    applied_sc = 0
    conf_lines = ["# Managed by GRE Panel — Zero-Downtime Tunnel Performance Pack"]
    for k, v in sysctls:
        proc_p = Path("/proc/sys/" + k.replace(".", "/"))
        if not proc_p.is_file():
            continue
        r = subprocess.run(["sysctl", "-w", f"{k}={v}"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=4)
        if r.returncode == 0:
            applied_sc += 1
            conf_lines.append(f"{k} = {v}")
    try:
        Path("/etc/sysctl.d").mkdir(parents=True, exist_ok=True)
        Path("/etc/sysctl.d/99-gre-perf.conf").write_text("\n".join(conf_lines) + "\n", encoding="utf-8")
    except Exception:
        pass
    if applied_sc > 0:
        ok_steps += 1
    results.append(f"Kernel Sysctl & Conntrack : Applied {applied_sc}/{len(sysctls)} params (saved to 99-gre-perf.conf)")

    # 2. Multi-core RPS / RFS packet steering
    total_steps += 1
    cpus = os.cpu_count() or 1
    nic = _default_nic()
    tun_devs = [t["dev"] for t in list_tunnels() if t.get("state") == "Connected"]
    if cpus > 1:
        mask_val = (1 << min(cpus, 64)) - 1
        mask_hex = f"{mask_val:x}"
        try:
            subprocess.run(["sysctl", "-w", "net.core.rps_sock_flow_entries=32768"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=4)
        except Exception:
            pass
        steered = 0
        target_ifaces = ([nic] if nic else []) + tun_devs
        for iface in target_ifaces:
            q_paths = glob.glob(f"/sys/class/net/{iface}/queues/rx-*/rps_cpus")
            if not q_paths:
                continue
            per_q = max(2048, 32768 // max(1, len(q_paths)))
            for qp in q_paths:
                try:
                    Path(qp).write_text(mask_hex + "\n", encoding="utf-8")
                    fc = Path(qp).with_name("rps_flow_cnt")
                    if fc.is_file():
                        fc.write_text(f"{per_q}\n", encoding="utf-8")
                    steered += 1
                except Exception:
                    pass
        if steered > 0:
            ok_steps += 1
            results.append(f"Multi-Core RPS / RFS      : Enabled across {cpus} vCPUs ({steered} RX queue(s), mask 0x{mask_hex})")
        else:
            results.append(f"Multi-Core RPS / RFS      : Skipped (no writable RX queues found)")
    else:
        ok_steps += 1
        results.append("Multi-Core RPS / RFS      : Single-vCPU server (not needed)")

    # 3. Atomic tc qdisc replace (fq on outer NIC, cake/fq_codel on tunnels)
    total_steps += 1
    if shutil.which("tc"):
        q_notes = []
        if nic:
            r_nic = subprocess.run(["tc", "qdisc", "replace", "dev", nic, "root", "fq"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
            q_notes.append(f"{nic}=fq" if r_nic.returncode == 0 else f"{nic}=keep")
        tun_q_ok = 0
        tun_q_kind = "fq_codel"
        for td in tun_devs:
            r_ck = subprocess.run(["tc", "qdisc", "replace", "dev", td, "root", "cake", "besteffort", "diffserv4", "nat"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
            if r_ck.returncode == 0:
                tun_q_ok += 1
                tun_q_kind = "cake"
            else:
                r_fc = subprocess.run(["tc", "qdisc", "replace", "dev", td, "root", "fq_codel"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
                if r_fc.returncode == 0:
                    tun_q_ok += 1
        if tun_devs:
            q_notes.append(f"{tun_q_ok}/{len(tun_devs)} tunnels={tun_q_kind}")
        ok_steps += 1
        results.append("Queueing (Zero-Downtime)  : " + (", ".join(q_notes) or "OK"))
    else:
        results.append("Queueing (Zero-Downtime)  : Skipped (tc not installed)")

    # 4. Isolated additive TCP SYN MSS clamping (no flush, never touches existing firewall)
    total_steps += 1
    if shutil.which("nft"):
        nft_script = (
            "add table inet gre_perf_mss\n"
            "add chain inet gre_perf_mss forward { type filter hook forward priority mangle; policy accept; }\n"
            "flush chain inet gre_perf_mss forward\n"
            "add rule inet gre_perf_mss forward tcp flags syn / syn,rst tcp option maxseg size set rt mtu\n"
        )
        r_nft = subprocess.run(["nft", "-f", "-"], input=nft_script, capture_output=True, text=True, timeout=6)
        if r_nft.returncode == 0:
            ok_steps += 1
            results.append("TCP MSS Clamping (SYN)    : Active via isolated nft table (inet gre_perf_mss)")
        else:
            results.append(f"TCP MSS Clamping (SYN)    : Skipped ({(r_nft.stderr or '').strip()[:80]})")
    else:
        results.append("TCP MSS Clamping (SYN)    : Skipped (nft not installed)")

    results.append(f"Zero-Downtime Tunnel Performance Pack complete ({ok_steps}/{total_steps} steps active).")
    return ok_steps >= 2, "\n".join(results)


def run_firewall_audit() -> Tuple[bool, str, Dict[str, Any]]:
    """Inspect public listening sockets, active firewall (ufw/nft), and recent failed SSH logins."""
    listening: List[Dict[str, str]] = []
    try:
        res = subprocess.run(["ss", "-H", "-tulnp"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=6)
        for line in (res.stdout or "").splitlines():
            cols = line.split()
            if len(cols) < 5:
                continue
            proto = cols[0]
            local_addr = cols[4]
            proc = cols[6] if len(cols) >= 7 else ""
            m_proc = re.search(r'"([^"]+)"', proc)
            pname = m_proc.group(1) if m_proc else ""
            is_local = local_addr.startswith(("127.", "[::1]", "::1"))
            listening.append({
                "proto": proto,
                "addr": local_addr,
                "proc": pname,
                "public": "no" if is_local else "yes",
            })
    except Exception:
        pass

    fw_lines: List[str] = []
    if shutil.which("ufw"):
        try:
            r = subprocess.run(["ufw", "status"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
            fw_lines.append("UFW: " + ((r.stdout or "").splitlines()[0] if r.stdout else "unknown"))
        except Exception:
            pass
    if shutil.which("nft"):
        try:
            r = subprocess.run(["nft", "list", "tables"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
            tbls = [ln.strip() for ln in (r.stdout or "").splitlines() if ln.strip()]
            fw_lines.append(f"nftables: {len(tbls)} table(s)" + (f" ({', '.join(tbls[:6])})" if tbls else ""))
        except Exception:
            pass

    failed_ssh = 0
    recent_ips: Dict[str, int] = {}
    auth_txt = ""
    try:
        rj = subprocess.run(
            ["journalctl", "-u", "ssh", "-u", "sshd", "--since", "24 hours ago", "--no-pager", "-q"],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=6,
        )
        if rj.returncode == 0 and rj.stdout:
            auth_txt = rj.stdout
    except Exception:
        pass
    if not auth_txt and Path("/var/log/auth.log").is_file():
        try:
            auth_txt = Path("/var/log/auth.log").read_text(encoding="utf-8", errors="ignore")[-200000:]
        except Exception:
            pass
    for ln in auth_txt.splitlines():
        if "Failed password" in ln or "Invalid user" in ln:
            failed_ssh += 1
            mip = re.search(r"from\s+([0-9a-fA-F:.]+)", ln)
            if mip:
                ip = mip.group(1)
                recent_ips[ip] = recent_ips.get(ip, 0) + 1

    pub_ports = [x for x in listening if x["public"] == "yes"]
    top_attackers = sorted(recent_ips.items(), key=lambda kv: kv[1], reverse=True)[:5]

    out_lines = [
        f"Public Listening Sockets : {len(pub_ports)} (total {len(listening)})",
        f"Firewall Status          : {' | '.join(fw_lines) or 'None detected'}",
        f"Failed SSH Logins (24h)  : {failed_ssh}",
    ]
    if top_attackers:
        out_lines.append("Top Failed SSH IPs       : " + ", ".join(f"{ip} ({cnt}x)" for ip, cnt in top_attackers))
    out_lines.append("")
    out_lines.append("Public Ports:")
    for x in pub_ports[:30]:
        out_lines.append(f"  {x['proto'].upper():4s} {x['addr']:26s} {x['proc'] or '-'}")

    return True, "\n".join(out_lines), {
        "listening": listening[:60],
        "public_count": len(pub_ports),
        "firewall": fw_lines,
        "failed_ssh_24h": failed_ssh,
        "top_attackers": [{"ip": ip, "count": cnt} for ip, cnt in top_attackers],
    }


async def handle_rpc(msg: Dict[str, Any]) -> Dict[str, Any]:
    req_id = msg.get("id", "")
    action = msg.get("action", "")
    params = msg.get("params") or {}
    ok = False
    out = ""

    if action == "rename_server":
        name = str(params.get("name", "")).strip()
        ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, ["rename-server", name], 15)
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
            "dns_quad9": ["dns-set", "Quad9"],
            "dns_cloudflare": ["dns-set", "Cloudflare"],
            "dns_google": ["dns-set", "Google"],
            "dns_restore": ["dns-set", "restore"],
            "forwarding_enable": ["forwarding", "4"],
            "benchmark": ["benchmark"],
            "media_ip_check": ["media-ip-check"],
            "auto_update_on": ["auto-update", "on"],
            "auto_update_off": ["auto-update", "off"],
            "auto_update_status": ["auto-update", "status"],
            "shortcut_install": ["shortcut", "install"],
            "shortcut_remove": ["shortcut", "remove"],
            "shortcut_status": ["shortcut", "status"],
            "setup_monitoring": ["setup-monitoring"],
            "telegram_report": ["telegram-report"],
        }
        if act == "update_script":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, sync_script_from_panel)
        elif act == "media_ip_check":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_media_ip_check, "6")
        elif act == "benchmark":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_fast_benchmark)
        elif act == "osupdate":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_os_update)
        elif act == "tunnel_perf_pack":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_tunnel_perf_pack)
        elif act == "update_script_github":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, sync_script_from_github)
        elif act == "update_agent":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, update_agent_from_panel)
        elif act == "swap_custom":
            mb = str(params.get("value", "")).strip()
            if not mb.isdigit() or not (128 <= int(mb) <= 65536):
                ok, out = False, "Swap size must be between 128 and 65536 MB."
            else:
                ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, ["swap", mb], 120)
        elif act == "forwarding_enable":
            ok4, out4 = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, ["forwarding", "4"], 25)
            ok6, out6 = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, ["forwarding", "6"], 25)
            ok = ok4 or ok6
            out = "\n".join(x for x in (out4, out6) if x) or ("IPv4/IPv6 forwarding enabled." if ok else "Failed.")
        elif act in mapping:
            tmo = 300 if act in ("optimize", "osupdate", "benchmark", "media_ip_check") else 75
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, mapping[act], tmo)
        else:
            out = f"Unsupported action: {act}"
    elif action == "tunnel_action":
        pn = str(params.get("peer_number", "1"))
        act = str(params.get("action", "status"))
        if act == "speed-listen":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, start_speed_listener, pn)
        elif act == "speed-test":
            dur = int(params.get("duration", 4) or 4)
            par = int(params.get("streams", 24) or 24)
            om = int(params.get("omit", 1) if params.get("omit") is not None else 1)
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_speed_test, pn, dur, par, om)
        elif act == "jitter-test":
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_jitter_test, pn)
        else:
            prefix = [] if pn == "legacy" else ["--peer", pn]
            args = prefix + ([act, "bidir"] if act == "speed-test" else [act])
            tmo = 120 if act == "speed-test" else 50
            ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, args, tmo)
    elif action == "switch_mode":
        pn = str(params.get("peer_number", "1"))
        mode = str(params.get("mode", "gre"))
        prefix = [] if pn == "legacy" else ["--peer", pn]
        ok, out = await asyncio.get_running_loop().run_in_executor(None, run_gre_cmd, prefix + ["switch-mode", "--yes", mode], 55)
    elif action == "traffic_limit":
        pn = str(params.get("peer_number", "1"))
        op = str(params.get("op", "get"))
        per = str(params.get("period", "monthly"))
        dr = str(params.get("direction", "both"))
        gib = str(params.get("limit_gib", ""))
        ok, out = await asyncio.get_running_loop().run_in_executor(None, manage_traffic_limit, pn, op, per, dr, gib)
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
        t_name = str(params.get("name", "")).strip()
        if ok and t_name:
            try:
                dev = "gre-tunnel" if pn == "legacy" else f"gre-iran{pn}"
                ndir = Path("/etc/gre-tunnel/names")
                ndir.mkdir(parents=True, exist_ok=True)
                (ndir / f"{dev}.name").write_text(t_name + "\n", encoding="utf-8")
            except Exception:
                pass
    elif action == "exec_shell":
        cmd = str(params.get("command", ""))
        tmo = int(params.get("timeout", 25) or 25)
        ok, out = await asyncio.get_running_loop().run_in_executor(None, exec_shell_cmd, cmd, tmo)
    elif action == "change_password":
        uname = str(params.get("username", "root"))
        pw = str(params.get("password", ""))
        ok, out = await asyncio.get_running_loop().run_in_executor(None, change_system_password, uname, pw)
    elif action == "port_stats":
        ok, out, data_out = await asyncio.get_running_loop().run_in_executor(None, get_port_stats)
        return {"type": "rpc_result", "id": req_id, "ok": ok, "output": out, "data": data_out}
    elif action == "firewall_audit":
        ok, out, data_out = await asyncio.get_running_loop().run_in_executor(None, run_firewall_audit)
        return {"type": "rpc_result", "id": req_id, "ok": ok, "output": out, "data": data_out}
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
    reconnect_delay = 2.0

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
            reconnect_delay = 2.0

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
                    await asyncio.sleep(5.0 + random.uniform(-0.4, 0.4))

            async def _run_and_reply(rpc_msg: Dict[str, Any]) -> None:
                try:
                    resp = await handle_rpc(rpc_msg)
                    if not ws.closed:
                        await ws.send(json.dumps(resp))
                except Exception as exc:
                    if not ws.closed:
                        try:
                            await ws.send(json.dumps({
                                "type": "rpc_result",
                                "id": rpc_msg.get("id", ""),
                                "ok": False,
                                "output": f"RPC error: {exc}",
                            }))
                        except Exception:
                            pass

            active_streams: Dict[str, asyncio.subprocess.Process] = {}

            async def _run_stream(s_msg: Dict[str, Any]) -> None:
                sid = str(s_msg.get("stream_id", ""))
                cmd = str(s_msg.get("command", "")).strip()
                tmo = max(5, min(300, int(s_msg.get("timeout", 120) or 120)))
                if not sid or not cmd:
                    return
                proc: Optional[asyncio.subprocess.Process] = None
                try:
                    proc = await asyncio.create_subprocess_exec(
                        "bash", "-lc", cmd,
                        stdin=asyncio.subprocess.DEVNULL,
                        stdout=asyncio.subprocess.PIPE,
                        stderr=asyncio.subprocess.STDOUT,
                        env={**os.environ, "TERM": "xterm", "NO_COLOR": "1", "LC_ALL": "C"},
                    )
                    active_streams[sid] = proc
                    deadline = time.monotonic() + tmo
                    assert proc.stdout is not None
                    while not ws.closed:
                        rem = deadline - time.monotonic()
                        if rem <= 0:
                            try:
                                proc.kill()
                            except Exception:
                                pass
                            await ws.send(json.dumps({"type": "stream_chunk", "stream_id": sid, "data": f"\n[Timed out after {tmo}s]\n"}))
                            break
                        try:
                            chunk = await asyncio.wait_for(proc.stdout.read(2048), timeout=min(1.0, rem))
                        except asyncio.TimeoutError:
                            if proc.returncode is not None:
                                break
                            continue
                        if not chunk:
                            break
                        await ws.send(json.dumps({"type": "stream_chunk", "stream_id": sid, "data": chunk.decode("utf-8", errors="replace")}))
                    rc = await proc.wait()
                    if not ws.closed:
                        await ws.send(json.dumps({"type": "stream_end", "stream_id": sid, "code": rc}))
                except Exception as exc:
                    if not ws.closed:
                        try:
                            await ws.send(json.dumps({"type": "stream_chunk", "stream_id": sid, "data": f"[Stream error: {exc}]\n"}))
                            await ws.send(json.dumps({"type": "stream_end", "stream_id": sid, "code": -1}))
                        except Exception:
                            pass
                finally:
                    active_streams.pop(sid, None)
                    if proc and proc.returncode is None:
                        try:
                            proc.kill()
                        except Exception:
                            pass

            async def receiver() -> None:
                while not ws.closed:
                    raw = await ws.recv()
                    if raw is None:
                        break
                    msg = json.loads(raw)
                    mtype = msg.get("type")
                    if mtype == "rpc":
                        asyncio.create_task(_run_and_reply(msg))
                    elif mtype == "stream_start":
                        asyncio.create_task(_run_stream(msg))
                    elif mtype == "stream_kill":
                        p = active_streams.get(str(msg.get("stream_id", "")))
                        if p and p.returncode is None:
                            try:
                                p.kill()
                            except Exception:
                                pass

            async def prober() -> None:
                while not ws.closed:
                    try:
                        await probe_connected_tunnels()
                    except Exception:
                        pass
                    await asyncio.sleep(8.0 + random.uniform(-0.6, 0.6))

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
        sleep_s = min(30.0, reconnect_delay) + random.uniform(0.0, 1.0)
        reconnect_delay = min(30.0, reconnect_delay * 1.8)
        await asyncio.sleep(sleep_s)


if __name__ == "__main__":
    asyncio.run(agent_main())
