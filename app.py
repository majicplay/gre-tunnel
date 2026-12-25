import asyncio
import base64
import hashlib
import hmac
import json
import os
import random
import re
import secrets
import struct
import time
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from fastapi import Depends, FastAPI, HTTPException, Request, Response, WebSocket, WebSocketDisconnect
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import HTMLResponse, PlainTextResponse
from pydantic import BaseModel

from db import Database, DEFAULT_PANEL_URL, hash_password, verify_password
from ssh_bootstrap import bootstrap_node_via_ssh
from tg_bot import PanelTelegramBot, VALID_MODES, html_esc
import storage
from routers.nodes import build_nodes_router
from routers.tunnels import build_tunnels_router
from routers.automation import build_automation_router

BASE_DIR = Path(__file__).resolve().parent
ROOT_DIR = BASE_DIR.parent
STATIC_DIR = BASE_DIR / "static"
STATIC_INDEX = STATIC_DIR / "index.html"
GRE_TUNNEL_SH = Path(os.environ.get("GRE_TUNNEL_SH", str(ROOT_DIR / "gre-tunnel.sh")))
AGENT_PY = ROOT_DIR / "agent" / "gre-agent.py"
INSTALL_NODE_SH = ROOT_DIR / "install-node.sh"

SESSION_COOKIE = "gre_panel_session"
SESSION_TTL = 86400 * 7
_panel_start_ts = time.time()
_watchdog_last_ts = 0.0
NAME_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9 _.-]{0,31}$")

db = Database()


def _detect_db_path() -> str:
    for attr in ("db_path", "path", "filename"):
        val = getattr(db, attr, None)
        if val:
            return str(val)
    return os.environ.get("GRE_PANEL_DB", "/var/lib/gre-panel/panel.db")


storage.configure(_detect_db_path())


def _get_setting_int(key: str, default: int, lo: int, hi: int) -> int:
    try:
        v = int(float(db.get_setting(key, str(default))))
        return max(lo, min(hi, v))
    except Exception:
        return default


# Pure-Python RFC 6238 TOTP (zero external deps)
def _totp_gen_secret() -> str:
    return base64.b32encode(secrets.token_bytes(20)).decode("ascii").rstrip("=")


def _totp_code(secret_b32: str, counter: int) -> str:
    pad = "=" * ((8 - len(secret_b32) % 8) % 8)
    key = base64.b32decode(secret_b32.upper() + pad, casefold=True)
    msg = struct.pack(">Q", counter)
    digest = hmac.new(key, msg, hashlib.sha1).digest()
    off = digest[-1] & 0x0F
    code_int = (struct.unpack(">I", digest[off : off + 4])[0] & 0x7FFFFFFF) % 1000000
    return f"{code_int:06d}"


def _totp_verify(secret_b32: str, code: str, window: int = 1) -> bool:
    clean = re.sub(r"\s+", "", str(code or ""))
    if not clean.isdigit() or len(clean) != 6 or not secret_b32:
        return False
    now_step = int(time.time() // 30)
    for delta in range(-window, window + 1):
        try:
            if hmac.compare_digest(_totp_code(secret_b32, now_step + delta), clean):
                return True
        except Exception:
            return False
    return False


# Per-IP login rate limiting (5 fails -> 5-minute lockout)
_login_fails: Dict[str, List[float]] = {}
_login_locked_until: Dict[str, float] = {}


def _check_login_rate_limit(ip: str) -> Optional[int]:
    now = time.time()
    until = _login_locked_until.get(ip, 0.0)
    if until > now:
        return int(until - now)
    return None


def _record_login_fail(ip: str) -> Tuple[int, bool]:
    now = time.time()
    hist = [t for t in _login_fails.get(ip, []) if now - t < 600]
    hist.append(now)
    _login_fails[ip] = hist
    locked = False
    if len(hist) >= 5:
        _login_locked_until[ip] = now + 300
        _login_fails[ip] = []
        locked = True
    return len(hist), locked


def _clear_login_fails(ip: str) -> None:
    _login_fails.pop(ip, None)
    _login_locked_until.pop(ip, None)


# Live Browser WebSocket Hub with Delta Updates
_ui_sockets: set = set()
_ui_broadcast_pending = False
_last_ui_snapshot: Dict[str, str] = {}


def _build_overview_payload(base_url: str = "") -> Dict[str, Any]:
    nodes = db.list_nodes()
    for n in nodes:
        n.pop("node_token", None)
    tunnels = db.list_paired_tunnels()
    panel_url = db.get_setting("panel_url") or base_url.rstrip("/")
    join_token = db.get_setting("join_token")
    return {
        "nodes": nodes,
        "tunnels": tunnels,
        "logs": db.list_logs(40),
        "panel_url": panel_url,
        "join_token": join_token,
        "protocols": list(VALID_MODES),
        "tg_configured": bool(db.get_setting("tg_bot_token") and db.get_setting("tg_chat_id")),
        "tg_error": getattr(tg_bot, "last_error", ""),
        "panel_versions": {
            "agent_sha": storage.file_meta_cached(AGENT_PY).get("sha256", ""),
            "script_sha": storage.file_meta_cached(GRE_TUNNEL_SH).get("sha256", ""),
        },
        "node_meta": storage.get_all_node_meta(),
        "uptime_24h": storage.compute_uptime_24h(60.0),
        "totp_enabled": db.get_setting("totp_enabled", "0") == "1",
        "bw_usage": storage.get_all_bw_usage(5.0),
        "failover_pairs": storage.list_failover_pairs(),
        "schedules": storage.list_proto_schedules(),
    }


async def _broadcast_ui_debounced():
    global _ui_broadcast_pending, _last_ui_snapshot
    if _ui_broadcast_pending or not _ui_sockets:
        return
    _ui_broadcast_pending = True
    try:
        await asyncio.sleep(1.5)
        if not _ui_sockets:
            return
        full = await asyncio.to_thread(_build_overview_payload)
        delta: Dict[str, Any] = {}
        new_snap: Dict[str, str] = {}
        for k, v in full.items():
            enc = json.dumps(v, sort_keys=True, separators=(",", ":"))
            new_snap[k] = enc
            if _last_ui_snapshot.get(k) != enc:
                delta[k] = v
        _last_ui_snapshot = new_snap
        if not delta:
            return
        payload = {"type": "delta", "data": delta}
        dead = []
        for ws in list(_ui_sockets):
            try:
                await ws.send_json(payload)
            except Exception:
                dead.append(ws)
        for ws in dead:
            _ui_sockets.discard(ws)
    finally:
        _ui_broadcast_pending = False


def schedule_ui_broadcast():
    if not _ui_sockets or _ui_broadcast_pending:
        return
    try:
        asyncio.get_running_loop().create_task(_broadcast_ui_debounced())
    except RuntimeError:
        pass

async def broadcast_node_tick(node_id: str, public_ip: Optional[str], metrics: Dict[str, Any], tunnels: List[Dict[str, Any]]):
    if not _ui_sockets:
        return
    payload = {
        "type": "node_tick",
        "data": {
            "id": node_id,
            "status": "online",
            "public_ip": public_ip,
            "metrics": metrics,
            "tunnels": tunnels,
            "last_seen": int(time.time()),
        },
    }
    dead = []
    for ws in list(_ui_sockets):
        try:
            await ws.send_json(payload)
        except Exception:
            dead.append(ws)
    for ws in dead:
        _ui_sockets.discard(ws)



async def _send_tg_alert_buttons(text: str, buttons: List[List[Dict[str, str]]]) -> None:
    if db.get_setting("tg_alerts", "1") != "1":
        return
    token = (db.get_setting("tg_bot_token", "") or "").strip()
    chat_id = (db.get_setting("tg_chat_id", "") or "").strip()
    if not token or not chat_id:
        return
    import urllib.request as _ureq
    payload = json.dumps({
        "chat_id": chat_id,
        "text": text,
        "parse_mode": "HTML",
        "reply_markup": {"inline_keyboard": buttons},
    }).encode("utf-8")
    url = f"https://api.telegram.org/bot{token}/sendMessage"

    def _post():
        req = _ureq.Request(url, data=payload, headers={"Content-Type": "application/json"}, method="POST")
        with _ureq.urlopen(req, timeout=10) as resp:
            return resp.read()

    try:
        await asyncio.to_thread(_post)
    except Exception:
        try:
            await tg_bot.send_alert(text)
        except Exception:
            pass


# Live Console Stream Registry: stream_id -> browser WebSocket
_console_streams: Dict[str, WebSocket] = {}


class PanelManager:
    def __init__(self, database: Database):
        self.db = database
        self.sockets: Dict[str, WebSocket] = {}
        self.pending: Dict[str, asyncio.Future] = {}
        self.bot: Optional[PanelTelegramBot] = None
        self._creating_tunnels: int = 0

    def is_connected(self, node_id: str) -> bool:
        return node_id in self.sockets

    async def attach(self, node_id: str, ws: WebSocket):
        prev = self.sockets.get(node_id)
        if prev and prev is not ws:
            try:
                await prev.close()
            except Exception:
                pass
        was_offline = (self.db.get_node(node_id) or {}).get("status") != "online"
        self.sockets[node_id] = ws
        self.db.set_node_status(node_id, "online")
        if was_offline and self.bot:
            n = self.db.get_node(node_id)
            if n and n.get("last_seen", 0) > 0:
                await self.bot.send_alert(
                    f"✅ <b>Server Online</b>\n<b>{html_esc(n['name'])}</b> (<code>{html_esc(n['public_ip'])}</code>) connected."
                )

    async def detach(self, node_id: str, ws: WebSocket):
        if self.sockets.get(node_id) is ws:
            del self.sockets[node_id]
            self.db.set_node_status(node_id, "offline")

    def resolve_rpc(self, req_id: str, payload: Dict[str, Any]):
        fut = self.pending.pop(req_id, None)
        if fut and not fut.done():
            fut.set_result(payload)

    async def send_rpc(
        self, node_id: str, action: str, params: Optional[Dict[str, Any]] = None, timeout: float = 65.0
    ) -> Tuple[bool, str, Any]:
        ws = self.sockets.get(node_id)
        if not ws:
            return False, "Server agent is offline.", None
        req_id = secrets.token_hex(8)
        loop = asyncio.get_running_loop()
        fut = loop.create_future()
        self.pending[req_id] = fut
        try:
            await ws.send_json({"type": "rpc", "id": req_id, "action": action, "params": params or {}})
            res = await asyncio.wait_for(fut, timeout=timeout)
            return bool(res.get("ok")), str(res.get("output", "")), res.get("data")
        except asyncio.TimeoutError:
            self.pending.pop(req_id, None)
            return False, f"Timed out after {int(timeout)}s waiting for agent.", None
        except Exception as e:
            self.pending.pop(req_id, None)
            return False, f"Agent RPC error: {e}", None

    async def ssh_add_node(
        self,
        host: str,
        port: int,
        username: str,
        password: Optional[str],
        private_key: Optional[str],
        role: str,
        name: str,
        panel_url: Optional[str] = None,
        source: str = "web",
        key_passphrase: Optional[str] = None,
    ) -> Tuple[bool, str]:
        p_url = (panel_url or self.db.get_setting("panel_url") or DEFAULT_PANEL_URL).rstrip("/")
        j_tok = self.db.get_setting("join_token")
        ok, out = await bootstrap_node_via_ssh(
            host=host,
            port=port,
            username=username,
            password=password,
            private_key=private_key,
            key_passphrase=key_passphrase,
            panel_url=p_url,
            join_token=j_tok,
            role=role,
            node_name=name,
        )
        self.db.add_log(source, "ssh_add_node", f"{host} ({role}): {'OK' if ok else 'Failed'}", ok)
        return ok, out

    async def rename_node(self, node_id: str, new_name: str, role: Optional[str] = None, source: str = "web") -> Tuple[bool, str]:
        clean = (new_name or "").strip()
        if not NAME_RE.match(clean) or clean.endswith(" "):
            return False, "Use 1-32 letters, numbers, spaces, . _ or - (start with letter/number)."
        if not self.db.rename_node(node_id, clean, role=role):
            return False, "Server not found."
        try:
            storage.sync_paired_tunnel_names(node_id)
        except Exception:
            pass
        if self.is_connected(node_id):
            await self.send_rpc(node_id, "rename_server", {"name": clean}, timeout=10.0)
        self.db.add_log(source, "rename_node", f"{node_id} -> {clean}", True)
        return True, f"Renamed to {clean}"

    async def toggle_node_role(self, node_id: str, source: str = "web") -> Tuple[bool, str]:
        n = self.db.get_node(node_id)
        if not n:
            return False, "Server not found."
        new_role = "kharej" if n["role"] == "iran" else "iran"
        self.db.set_node_role(node_id, new_role)
        self.db.add_log(source, "change_role", f"{n['name']} -> {new_role}", True)
        return True, f"{n['name']} role changed to {new_role.upper()}"

    async def delete_node(self, node_id: str, source: str = "web") -> Tuple[bool, str]:
        n = self.db.get_node(node_id)
        if not n:
            return False, "Server not found."
        self.db.delete_node(node_id)
        self.db.add_log(source, "delete_node", f"Removed {n['name']}", True)
        return True, f"Removed {n['name']} from panel."

    async def run_node_action(self, node_id: str, action: str, source: str = "web", value: str = "") -> Tuple[bool, str]:
        allowed = {
            "doctor", "automtu", "fixip", "optimize", "cleandisk", "osupdate", "reboot", "update_script", "update_script_github", "update_agent",
            "bbr", "forwarding", "forwarding_enable", "ipv6_on", "ipv6_off", "file_limit", "tcp_cleanup", "socket_buffers",
            "swap_auto", "swap_custom", "swap_remove",
            "dns_test", "dns_quad9", "dns_cloudflare", "dns_google", "dns_restore",
            "benchmark", "media_ip_check",
            "auto_update_on", "auto_update_off", "auto_update_status",
            "shortcut_install", "shortcut_remove", "shortcut_status",
            "setup_monitoring", "telegram_report", "tunnel_perf_pack",
        }
        if action not in allowed:
            return False, f"Unsupported action: {action}"
        timeout = 310.0 if action in ("optimize", "osupdate", "benchmark", "media_ip_check") else 75.0
        payload = {"action": action}
        if value:
            payload["value"] = value
        ok, out, _ = await self.send_rpc(node_id, "server_action", payload, timeout=timeout)
        n = self.db.get_node(node_id) or {"name": node_id}
        self.db.add_log(source, f"node:{action}", f"{n['name']}: {out[:160]}", ok)
        return ok, out or ("Done." if ok else "Failed.")

    async def run_node_tunnel_action(
        self, node_id: str, peer_number: Any, action: str, source: str = "web"
    ) -> Tuple[bool, str]:
        n = self.db.get_node(node_id)
        if not n:
            return False, "Server not found."
        rpc_act = {
            "test": "test", "jitter": "jitter-test", "mtu": "mtu-test", "delete": "uninstall",
            "speedtest": "speed-test", "speedlisten": "speed-listen", "peer_preview": "peer-preview",
        }.get(action, action)
        tmo = 95.0 if rpc_act == "speed-test" else 55.0
        ok, out, _ = await self.send_rpc(
            node_id, "tunnel_action", {"peer_number": str(peer_number), "action": rpc_act}, timeout=tmo
        )
        self.db.add_log(source, f"node_tunnel:{action}", f"{n['name']} #{peer_number}: {out[:140]}", ok)
        return ok, out or ("Done." if ok else "Failed.")

    async def switch_node_tunnel_mode(
        self, node_id: str, peer_number: Any, new_mode: str, source: str = "web"
    ) -> Tuple[bool, str]:
        n = self.db.get_node(node_id)
        if not n:
            return False, "Server not found."
        if new_mode not in VALID_MODES:
            return False, f"Invalid protocol: {new_mode}"
        ok, out, _ = await self.send_rpc(
            node_id, "switch_mode", {"peer_number": str(peer_number), "mode": new_mode}, timeout=60.0
        )
        self.db.add_log(source, "node_tunnel:switch_mode", f"{n['name']} #{peer_number} -> {new_mode}", ok)
        return ok, out or ("Done." if ok else "Failed.")

    async def port_list(self, node_id: str, peer_number: Any) -> Tuple[bool, str]:
        ok, out, _ = await self.send_rpc(
            node_id, "tunnel_action", {"peer_number": str(peer_number), "action": "ports"}, timeout=20.0
        )
        return ok, out or ("No port rules." if ok else "Failed to list ports.")

    async def port_rule(
        self,
        node_id: str,
        op: str,
        peer_number: Any,
        proto: str,
        listen_ip: str,
        ports: str,
        peer_port: str = "",
        source: str = "web",
    ) -> Tuple[bool, str]:
        ok, out, _ = await self.send_rpc(
            node_id,
            "port_rule",
            {
                "op": op,
                "peer_number": str(peer_number),
                "proto": proto,
                "listen_ip": listen_ip,
                "ports": ports,
                "peer_port": peer_port,
            },
            timeout=30.0,
        )
        self.db.add_log(source, op, f"{node_id} #{peer_number} {proto} {listen_ip}:{ports}", ok)
        return ok, out or ("Done." if ok else "Failed.")

    async def create_paired_tunnel(
        self,
        kharej_node_id: str,
        iran_node_id: str,
        protocol: str,
        profile: str = "normal",
        enable_ipsec: bool = False,
        name: str = "",
        udp_port: str = "",
        vni: str = "",
        source: str = "web",
    ) -> Tuple[bool, str, Optional[Dict[str, Any]]]:
        proto = (protocol or "gre").lower().strip()
        if proto not in VALID_MODES:
            return False, f"Invalid protocol: {proto}", None
        prof = "gaming" if (profile or "").lower() == "gaming" else "normal"
        if kharej_node_id == iran_node_id:
            return False, "Kharej and Iran must be two different servers.", None

        kh = self.db.get_node(kharej_node_id)
        ir = self.db.get_node(iran_node_id)
        if not kh or not ir:
            return False, "Selected Kharej or Iran server not found.", None
        if not self.is_connected(kharej_node_id):
            return False, f"Kharej server '{kh['name']}' is offline.", None
        if not self.is_connected(iran_node_id):
            return False, f"Iran server '{ir['name']}' is offline.", None
        if not kh.get("public_ip") or not ir.get("public_ip"):
            return False, "Both servers must report a valid public IP before creating a tunnel.", None

        peer_num = self.db.next_free_peer_number(kharej_node_id, iran_node_id)
        block = (peer_num - 1) * 4
        inner_a = f"10.200.{block // 256}.{block % 256 + 1}"
        inner_b = f"10.200.{block // 256}.{block % 256 + 2}"

        if proto in ("vxlan", "geneve"):
            vni = str(vni or random.randint(1000, 16000000))
            udp_port = str(udp_port or random.randint(20000, 59000))
        elif proto in ("fou-gre", "gue-ipip", "l2tp"):
            udp_port = str(udp_port or random.randint(20000, 59000))
            vni = ""
        else:
            udp_port, vni = "", ""

        ipsec_psk = secrets.token_hex(16) if enable_ipsec else ""

        kh_params = {
            "peer_number": peer_num,
            "role": "a",
            "local_ip": kh["public_ip"],
            "remote_ip": ir["public_ip"],
            "inner_a": inner_a,
            "inner_b": inner_b,
            "protocol": proto,
            "profile": prof,
            "udp_port": udp_port,
            "vni": vni,
            "ipsec_psk": ipsec_psk,
            "name": name,
        }
        ir_params = {
            **kh_params,
            "role": "b",
            "local_ip": ir["public_ip"],
            "remote_ip": kh["public_ip"],
        }

        self._creating_tunnels += 1
        try:
            (kh_ok, kh_out, _), (ir_ok, ir_out, _) = await asyncio.gather(
                self.send_rpc(kharej_node_id, "install_tunnel", kh_params, timeout=75.0),
                self.send_rpc(iran_node_id, "install_tunnel", ir_params, timeout=75.0),
            )

            if not (kh_ok and ir_ok):
                rollback_tasks = []
                if kh_ok:
                    rollback_tasks.append(self.send_rpc(kharej_node_id, "tunnel_action", {"peer_number": peer_num, "action": "uninstall"}, timeout=30.0))
                if ir_ok:
                    rollback_tasks.append(self.send_rpc(iran_node_id, "tunnel_action", {"peer_number": peer_num, "action": "uninstall"}, timeout=30.0))
                if rollback_tasks:
                    await asyncio.gather(*rollback_tasks)
                err = f"Kharej ({kh['name']}): {'OK' if kh_ok else kh_out}\nIran ({ir['name']}): {'OK' if ir_ok else ir_out}"
                self.db.add_log(source, "create_tunnel", err[:240], False)
                return False, err, None

            try:
                storage.remove_existing_paired_slot(kharej_node_id, iran_node_id, peer_num)
            except Exception:
                pass
            record = self.db.create_paired_tunnel({
                "name": name,
                "peer_number": peer_num,
                "kharej_peer_number": peer_num,
                "iran_peer_number": peer_num,
                "kharej_node_id": kharej_node_id,
                "iran_node_id": iran_node_id,
                "kharej_ip": kh["public_ip"],
                "iran_ip": ir["public_ip"],
                "inner_a": inner_a,
                "inner_b": inner_b,
                "protocol": proto,
                "profile": prof,
                "udp_port": udp_port,
                "vni": vni,
                "ipsec_psk": ipsec_psk,
            })
        finally:
            self._creating_tunnels = max(0, self._creating_tunnels - 1)
        p_ok, _, _ = await self.send_rpc(kharej_node_id, "tunnel_action", {"peer_number": peer_num, "action": "test"}, timeout=15.0)
        summary = (
            f"Paired tunnel #{peer_num} ({proto.upper()}{'+IPsec' if ipsec_psk else ''}, {prof}) deployed!\n"
            f"Kharej ({kh['name']}): {inner_a}\n"
            f"Iran ({ir['name']}): {inner_b}\n"
            f"Ping: {'Connected' if p_ok else 'No reply yet (check firewall)'}"
        )
        self.db.add_log(source, "create_tunnel", f"#{peer_num} {proto.upper()} {kh['name']} <-> {ir['name']}", True)
        return True, summary, record

    async def run_paired_tunnel_action(self, tid: int, action: str, source: str = "web") -> Tuple[bool, str]:
        t = self.db.get_paired_tunnel(tid)
        if not t:
            return False, "Paired tunnel not found."
        k_pn = t.get("kharej_peer_number") or t["peer_number"]
        i_pn = t.get("iran_peer_number") or t["peer_number"]
        pn = k_pn
        if action == "speedtest":
            l_ok, l_out, _ = await self.send_rpc(
                t["kharej_node_id"], "tunnel_action", {"peer_number": k_pn, "action": "speed-listen"}, timeout=75.0
            )
            if not l_ok:
                return False, f"[Kharej listener failed] {l_out}"
            if "already running" not in (l_out or "").lower() and "active" not in (l_out or "").lower():
                await asyncio.sleep(0.25)
            ok, out, _ = await self.send_rpc(
                t["iran_node_id"], "tunnel_action", {"peer_number": i_pn, "action": "speed-test", "direction": "bidir"}, timeout=65.0
            )
            if ok and out:
                try:
                    storage.save_speedtest_result(tid, t.get("protocol", ""), out)
                except Exception:
                    pass
            self.db.add_log(source, "tunnel:speedtest", f"#{pn} -> {'OK' if ok else 'Fail'}", ok)
            return ok, out or ("Speed test finished." if ok else "Speed test failed.")
        if action == "logs_iran":
            ok, out, _ = await self.send_rpc(t["iran_node_id"], "tunnel_action", {"peer_number": i_pn, "action": "logs"}, timeout=45.0)
            return ok, out
        if action in ("test", "jitter", "mtu", "bandwidth", "logs", "peer_preview"):
            map_act = {"test": "test", "jitter": "jitter-test", "mtu": "mtu-test", "bandwidth": "bandwidth", "logs": "logs", "peer_preview": "peer-preview"}[action]
            ok, out, _ = await self.send_rpc(t["kharej_node_id"], "tunnel_action", {"peer_number": k_pn, "action": map_act}, timeout=45.0)
            return ok, out
        if action == "automtu":
            (k_ok, k_out, _), (i_ok, i_out, _) = await asyncio.gather(
                self.send_rpc(t["kharej_node_id"], "server_action", {"action": "automtu"}, timeout=75.0),
                self.send_rpc(t["iran_node_id"], "server_action", {"action": "automtu"}, timeout=75.0),
            )
            ok = k_ok and i_ok
            out = f"[Kharej] {k_out or ('OK' if k_ok else 'Failed')}\n[Iran] {i_out or ('OK' if i_ok else 'Failed')}"
            self.db.add_log(source, "tunnel:automtu", f"#{pn} -> {'OK' if ok else 'Partial/Fail'}", ok)
            return ok, out
        if action in ("ping_both", "status"):
            rpc_act = "test" if action == "ping_both" else "status"
            (k_ok, k_out, _), (i_ok, i_out, _) = await asyncio.gather(
                self.send_rpc(t["kharej_node_id"], "tunnel_action", {"peer_number": k_pn, "action": rpc_act}, timeout=35.0),
                self.send_rpc(t["iran_node_id"], "tunnel_action", {"peer_number": i_pn, "action": rpc_act}, timeout=35.0),
            )
            ok = k_ok and i_ok
            out = f"[Kharej] {k_out or ('OK' if k_ok else 'Failed')}\n[Iran] {i_out or ('OK' if i_ok else 'Failed')}"
            return ok, out
        if action not in ("start", "restart", "down", "upgrade"):
            return False, f"Unsupported tunnel action: {action}"
        (k_ok, k_out, _), (i_ok, i_out, _) = await asyncio.gather(
            self.send_rpc(t["kharej_node_id"], "tunnel_action", {"peer_number": k_pn, "action": action}, timeout=40.0),
            self.send_rpc(t["iran_node_id"], "tunnel_action", {"peer_number": i_pn, "action": action}, timeout=40.0),
        )
        ok = k_ok and i_ok
        out = f"[Kharej] {k_out or ('OK' if k_ok else 'Failed')}\n[Iran] {i_out or ('OK' if i_ok else 'Failed')}"
        self.db.add_log(source, f"tunnel:{action}", f"#{pn} -> {'OK' if ok else 'Partial/Fail'}", ok)
        return ok, out

    async def switch_paired_tunnel_mode(self, tid: int, new_mode: str, source: str = "web") -> Tuple[bool, str]:
        mode = (new_mode or "").lower().strip()
        if mode not in VALID_MODES:
            return False, f"Invalid mode: {mode}"
        t = self.db.get_paired_tunnel(tid)
        if not t:
            return False, "Paired tunnel not found."
        orig_mode = (t.get("protocol") or "gre").lower().strip()
        k_pn = t.get("kharej_peer_number") or t["peer_number"]
        i_pn = t.get("iran_peer_number") or t["peer_number"]
        pn = k_pn
        (k_ok, k_out, _), (i_ok, i_out, _) = await asyncio.gather(
            self.send_rpc(t["kharej_node_id"], "switch_mode", {"peer_number": k_pn, "mode": mode}, timeout=50.0),
            self.send_rpc(t["iran_node_id"], "switch_mode", {"peer_number": i_pn, "mode": mode}, timeout=50.0),
        )
        ok = k_ok and i_ok
        rb_note = ""
        if ok:
            self.db.update_paired_tunnel_protocol(tid, mode)
        elif (k_ok != i_ok) and orig_mode in VALID_MODES and orig_mode != mode:
            if k_ok and not i_ok:
                rb_ok, _rb_out, _ = await self.send_rpc(
                    t["kharej_node_id"], "switch_mode", {"peer_number": k_pn, "mode": orig_mode}, timeout=40.0
                )
                rb_note = f"\n[Rollback] Reverted Kharej back to {orig_mode.upper()}: {'OK' if rb_ok else 'Failed'}"
            elif i_ok and not k_ok:
                rb_ok, _rb_out, _ = await self.send_rpc(
                    t["iran_node_id"], "switch_mode", {"peer_number": i_pn, "mode": orig_mode}, timeout=40.0
                )
                rb_note = f"\n[Rollback] Reverted Iran back to {orig_mode.upper()}: {'OK' if rb_ok else 'Failed'}"
        out = f"[Kharej] {k_out or ('OK' if k_ok else 'Failed')}\n[Iran] {i_out or ('OK' if i_ok else 'Failed')}{rb_note}"
        self.db.add_log(source, "switch_mode", f"#{pn} -> {mode.upper()}{' (rolled back)' if rb_note else ''}", ok)
        return ok, out

    async def benchmark_paired_tunnel_protocols(
        self, tid: int, protocols: Optional[List[str]] = None, source: str = "web"
    ) -> Tuple[bool, Dict[str, Any]]:
        t = self.db.get_paired_tunnel(tid)
        if not t:
            return False, {"error": "Paired tunnel not found."}
        orig_proto = (t.get("protocol") or "gre").lower()
        k_pn = t.get("kharej_peer_number") or t["peer_number"]
        i_pn = t.get("iran_peer_number") or t["peer_number"]
        candidates = [p.lower().strip() for p in (protocols or ["gre", "xgre", "ipip", "fou-gre", "vxlan"]) if p.lower().strip() in VALID_MODES]
        if orig_proto not in candidates:
            candidates.insert(0, orig_proto)
        results: List[Dict[str, Any]] = []
        current_proto = orig_proto
        try:
            for proto in candidates:
                if proto != current_proto:
                    sw_ok, sw_out = await self.switch_paired_tunnel_mode(tid, proto, source=source)
                    if not sw_ok:
                        results.append({"protocol": proto, "ok": False, "error": sw_out[:180], "score": -1})
                        continue
                    current_proto = proto
                    await asyncio.sleep(1.0)
                l_ok, l_out, _ = await self.send_rpc(
                    t["kharej_node_id"], "tunnel_action", {"peer_number": k_pn, "action": "speed-listen"}, timeout=35.0
                )
                if not l_ok:
                    results.append({"protocol": proto, "ok": False, "error": l_out[:180], "score": -1})
                    continue
                if "already running" not in (l_out or "").lower() and "active" not in (l_out or "").lower():
                    await asyncio.sleep(0.25)
                st_ok, st_out, _ = await self.send_rpc(
                    t["iran_node_id"],
                    "tunnel_action",
                    {"peer_number": i_pn, "action": "speed-test", "duration": 2, "streams": 12, "omit": 0},
                    timeout=35.0,
                )
                m = storage.parse_speedtest_metrics(st_out or "")
                dl = m.get("dl_mbps") or 0.0
                ul = m.get("ul_mbps") or 0.0
                ping = m.get("ping_ms")
                jit = m.get("jitter_ms")
                loss = m.get("loss_pct") if m.get("loss_pct") is not None else (0.0 if st_ok else 100.0)
                score = round((dl + ul) / 2.0 - (ping or 120.0) * 1.5 - (jit or 20.0) * 3.0 - loss * 10.0, 1) if st_ok else -1
                results.append({
                    "protocol": proto,
                    "ok": bool(st_ok),
                    "dl_mbps": dl,
                    "ul_mbps": ul,
                    "ping_ms": ping,
                    "jitter_ms": jit,
                    "loss_pct": loss,
                    "score": score,
                    "error": "" if st_ok else (st_out or "Failed")[:180],
                })
        finally:
            if current_proto != orig_proto:
                try:
                    await self.switch_paired_tunnel_mode(tid, orig_proto, source=source)
                except Exception:
                    pass
        results.sort(key=lambda r: (1 if r.get("ok") else 0, r.get("score", -1)), reverse=True)
        winner = next((r["protocol"] for r in results if r.get("ok")), orig_proto)
        self.db.add_log(source, "tunnel:benchmark", f"#{k_pn} tested {len(results)} protocols -> winner {winner.upper()}", True)
        return True, {"original": orig_proto, "winner": winner, "results": results}

    async def delete_paired_tunnel(self, tid: int, source: str = "web") -> Tuple[bool, str]:
        t = self.db.get_paired_tunnel(tid)
        if not t:
            return False, "Paired tunnel not found."
        k_pn = t.get("kharej_peer_number") or t["peer_number"]
        i_pn = t.get("iran_peer_number") or t["peer_number"]
        pn = k_pn
        (k_ok, k_out, _), (i_ok, i_out, _) = await asyncio.gather(
            self.send_rpc(t["kharej_node_id"], "tunnel_action", {"peer_number": k_pn, "action": "uninstall"}, timeout=40.0),
            self.send_rpc(t["iran_node_id"], "tunnel_action", {"peer_number": i_pn, "action": "uninstall"}, timeout=40.0),
        )
        self.db.delete_paired_tunnel(tid)
        out = f"[Kharej] {k_out or ('Removed' if k_ok else 'Offline/Skipped')}\n[Iran] {i_out or ('Removed' if i_ok else 'Offline/Skipped')}"
        self.db.add_log(source, "delete_tunnel", f"#{pn} removed", True)
        return True, out


manager = PanelManager(db)
tg_bot = PanelTelegramBot(db, manager)
manager.bot = tg_bot


async def _swing_failover_pair(fid: int, target_side: str, source: str = "auto-failover") -> Tuple[bool, str]:
    pair = await asyncio.to_thread(storage.get_failover_pair, fid)
    if not pair:
        return False, "Failover pair not found."
    from_tid = int(pair["primary_tid"] if target_side == "backup" else pair["backup_tid"])
    to_tid = int(pair["backup_tid"] if target_side == "backup" else pair["primary_tid"])
    t_from = db.get_paired_tunnel(from_tid)
    t_to = db.get_paired_tunnel(to_tid)
    if not t_from or not t_to:
        return False, "Primary or backup tunnel no longer exists."

    src_ir_nid = t_from["iran_node_id"]
    src_ir_pn = str(t_from.get("iran_peer_number") or t_from["peer_number"])
    dst_ir_nid = t_to["iran_node_id"]
    dst_ir_pn = str(t_to.get("iran_peer_number") or t_to["peer_number"])
    dst_ir_ip = t_to["iran_ip"]

    ok_l, raw_ports = await manager.port_list(src_ir_nid, src_ir_pn)
    rules = storage.parse_port_rules_py(raw_ports) if ok_l else []
    moved = 0
    for r in rules:
        await manager.port_rule(src_ir_nid, "port-remove", src_ir_pn, r["proto"], r["listen_ip"], r["ports"], "", source=source)
        ok_a, _ = await manager.port_rule(dst_ir_nid, "port-add", dst_ir_pn, r["proto"], dst_ir_ip, r["ports"], "", source=source)
        if ok_a:
            moved += 1

    await asyncio.to_thread(storage.update_failover_side, fid, target_side)

    msg = f"Swung {pair['name'] or ('Pair #' + str(fid))} -> {target_side.upper()} (#{t_to['peer_number']}), moved {moved}/{len(rules)} port rule(s)."
    db.add_log(source, "failover_swing", msg, True)
    await _send_tg_alert_buttons(
        f"🔀 <b>Port Failover Swing</b>\n{html_esc(msg)}",
        [[
            {"text": "🔄 Restart Primary", "callback_data": f"tun:restart:{pair['primary_tid']}"},
            {"text": "📡 Ping Primary", "callback_data": f"tun:test:{pair['primary_tid']}"},
        ]],
    )
    schedule_ui_broadcast()
    return True, msg


async def _watchdog_loop():
    global _watchdog_last_ts
    alerted_offline = set()
    alert_cooldowns: Dict[str, float] = {}
    bad_tunnel_since: Dict[int, float] = {}
    heal_stage: Dict[int, int] = {}
    last_hist_ts = 0.0
    last_opt_ts = 0.0
    last_speedtest_ts = 0.0
    last_report_day = ""
    last_renewal_day = ""

    def _can_alert(key: str, cooldown_sec: float) -> bool:
        now_t = time.time()
        if now_t - alert_cooldowns.get(key, 0.0) >= cooldown_sec:
            alert_cooldowns[key] = now_t
            return True
        return False

    while True:
        try:
            await asyncio.sleep(15.0)
            now = time.time()
            _watchdog_last_ts = now
            if now - last_opt_ts >= 3600.0:
                last_opt_ts = now
                try:
                    await asyncio.to_thread(storage.optimize_db)
                except Exception:
                    pass
            offline_sec = _get_setting_int("alert_offline_sec", 45, 15, 600)
            loss_thresh = _get_setting_int("alert_loss_pct", 25, 5, 100)
            disk_thresh = _get_setting_int("alert_disk_pct", 90, 50, 99)
            cooldown_sec = _get_setting_int("alert_cooldown_min", 15, 1, 1440) * 60.0

            auto_heal_on = db.get_setting("auto_heal_enabled", "0") == "1"
            heal_loss = _get_setting_int("auto_heal_loss_pct", 30, 10, 100)
            heal_dur = _get_setting_int("auto_heal_duration_sec", 60, 20, 600)
            failover_proto = (db.get_setting("auto_heal_failover_proto", "") or "").lower().strip()

            nodes = db.list_nodes()
            tunnels = db.list_paired_tunnels()
            node_map = {n["id"]: n for n in nodes}

            # 1. Server offline + disk threshold alerts
            for n in nodes:
                nid = n["id"]
                if n["status"] == "online":
                    if not manager.is_connected(nid) or (now - n.get("last_seen", 0) > offline_sec):
                        db.set_node_status(nid, "offline")
                        if nid not in alerted_offline and _can_alert(f"off:{nid}", cooldown_sec):
                            alerted_offline.add(nid)
                            await tg_bot.send_alert(
                                f"⚠️ <b>Server Offline</b>\n<b>{html_esc(n['name'])}</b> (<code>{html_esc(n['public_ip'])}</code>) offline &gt;{offline_sec}s."
                            )
                    else:
                        disk_p = storage.parse_float_pct((n.get("metrics") or {}).get("disk_pct"))
                        if disk_p >= disk_thresh and _can_alert(f"disk:{nid}", cooldown_sec):
                            await tg_bot.send_alert(
                                f"💾 <b>High Disk Usage</b>\n<b>{html_esc(n['name'])}</b> is at <b>{disk_p:.0f}%</b> (threshold {disk_thresh}%)."
                            )
                else:
                    if manager.is_connected(nid) and nid in alerted_offline:
                        alerted_offline.discard(nid)

            # 2. Record rolling 24h history every 30s
            if now - last_hist_ts >= 30.0:
                last_hist_ts = now
                try:
                    await asyncio.to_thread(storage.record_metrics_snapshot, nodes, tunnels)
                except Exception:
                    pass

            # 3. Packet-loss alerts & Auto-Heal / Protocol Failover
            for t in tunnels:
                tid = int(t["id"])
                kn = node_map.get(t.get("kharej_node_id"))
                in_ = node_map.get(t.get("iran_node_id"))
                if not (kn and in_ and kn.get("status") == "online" and in_.get("status") == "online"):
                    bad_tunnel_since.pop(tid, None)
                    continue
                k_pn = str(t.get("kharej_peer_number") or t.get("peer_number"))
                kt = next((x for x in kn.get("tunnels", []) if str(x.get("num")) == k_pn), None)
                if not kt:
                    continue
                probes = int(kt.get("probes") or 0)
                loss = float(kt.get("loss_pct") if kt.get("loss_pct") is not None else 0.0)
                is_down = kt.get("state") != "Connected"
                is_lossy = probes >= 3 and (kt.get("ping_ms") is None or loss >= loss_thresh)

                if is_lossy and _can_alert(f"loss:{tid}", cooldown_sec):
                    alt_p = "xgre" if (t.get("protocol") or "").lower() == "gre" else "gre"
                    await _send_tg_alert_buttons(
                        f"📉 <b>Tunnel Packet Loss</b>\n<b>#{t['peer_number']} {html_esc(t.get('name') or '')}</b> ({t['protocol'].upper()}): <b>{loss:.0f}% loss</b>.",
                        [[
                            {"text": "🔄 Restart Both", "callback_data": f"tun:restart:{tid}"},
                            {"text": "📡 Ping", "callback_data": f"tun:test:{tid}"},
                            {"text": f"🔀 Switch {alt_p.upper()}", "callback_data": f"tun:mode:{tid}:{alt_p}"},
                        ]],
                    )

                if auto_heal_on:
                    bad = is_down or (probes >= 3 and (kt.get("ping_ms") is None or loss >= heal_loss))
                    if bad:
                        since = bad_tunnel_since.setdefault(tid, now)
                        if now - since >= heal_dur:
                            stage = heal_stage.get(tid, 0)
                            if stage == 0:
                                heal_stage[tid] = 1
                                bad_tunnel_since[tid] = now
                                ok_h, _ = await manager.run_paired_tunnel_action(tid, "restart", source="auto-heal")
                                await tg_bot.send_alert(
                                    f"🩹 <b>Auto-Heal Restart</b>\n<b>#{t['peer_number']} {html_esc(t.get('name') or '')}</b> restarted (loss {loss:.0f}%): {'OK' if ok_h else 'Failed'}"
                                )
                            elif stage == 1 and failover_proto in VALID_MODES and failover_proto != (t.get("protocol") or "").lower():
                                heal_stage[tid] = 2
                                bad_tunnel_since[tid] = now
                                ok_f, _ = await manager.switch_paired_tunnel_mode(tid, failover_proto, source="auto-heal")
                                await tg_bot.send_alert(
                                    f"🔀 <b>Auto-Heal Failover</b>\n<b>#{t['peer_number']} {html_esc(t.get('name') or '')}</b> switched to <b>{failover_proto.upper()}</b>: {'OK' if ok_f else 'Failed'}"
                                )
                    else:
                        bad_tunnel_since.pop(tid, None)
                        heal_stage.pop(tid, None)

            # 4. Scheduled Daily Telegram Summary Report
            if db.get_setting("daily_report_enabled", "0") == "1":
                rep_hour = _get_setting_int("daily_report_hour", 9, 0, 23)
                today_str = time.strftime("%Y-%m-%d")
                cur_hour = int(time.strftime("%H"))
                if cur_hour == rep_hour and last_report_day != today_str:
                    last_report_day = today_str
                    on_cnt = sum(1 for n in nodes if n.get("status") == "online")
                    msg_lines = [
                        f"📊 <b>Daily GRE Panel Report ({today_str})</b>",
                        f"Servers Online: <b>{on_cnt}/{len(nodes)}</b> | Paired Tunnels: <b>{len(tunnels)}</b>",
                    ]
                    for t in tunnels[:12]:
                        kn = node_map.get(t.get("kharej_node_id")) or {}
                        k_pn = str(t.get("kharej_peer_number") or t.get("peer_number"))
                        kt = next((x for x in kn.get("tunnels", []) if str(x.get("num")) == k_pn), {})
                        p_str = f"{kt['ping_ms']}ms" if kt.get("ping_ms") is not None else "Down"
                        l_str = f"{kt.get('loss_pct', 0)}%"
                        msg_lines.append(f"• <b>#{t['peer_number']} {html_esc(t.get('name') or '')}</b> ({t['protocol'].upper()}): {p_str}, {l_str} loss")
                    await tg_bot.send_alert("\n".join(msg_lines))

            # 5. Scheduled Auto Speed Tests on Paired Tunnels
            st_hours = _get_setting_int("auto_speedtest_hours", 0, 0, 168)
            if st_hours > 0 and tunnels and (now - last_speedtest_ts >= st_hours * 3600):
                last_speedtest_ts = now
                for t in tunnels:
                    try:
                        await manager.run_paired_tunnel_action(int(t["id"]), "speedtest", source="scheduler")
                        await asyncio.sleep(2.0)
                    except Exception:
                        pass

            # 6. VPS Renewal Date Reminders (within 3 days)
            today_str_r = time.strftime("%Y-%m-%d")
            if last_renewal_day != today_str_r:
                last_renewal_day = today_str_r
                try:
                    import datetime as _dt
                    today_d = _dt.date.today()
                    meta_map = storage.get_all_node_meta()
                    exp_lines = []
                    for n in nodes:
                        rd = (meta_map.get(n["id"]) or {}).get("renewal_date", "").strip()
                        if not rd:
                            continue
                        try:
                            due = _dt.date.fromisoformat(rd)
                            days_left = (due - today_d).days
                            if days_left <= 3:
                                prov = (meta_map.get(n["id"]) or {}).get("provider", "")
                                cost = (meta_map.get(n["id"]) or {}).get("cost", "")
                                status_txt = "EXPIRED" if days_left < 0 else (f"due today" if days_left == 0 else f"in {days_left}d")
                                exp_lines.append(f"• <b>{html_esc(n['name'])}</b> {f'({html_esc(prov)}) ' if prov else ''}{f'[{html_esc(cost)}] ' if cost else ''}— <b>{status_txt}</b> ({rd})")
                        except Exception:
                            pass
                    if exp_lines:
                        await tg_bot.send_alert("💳 <b>VPS Renewal Reminder</b>\n" + "\n".join(exp_lines))
                except Exception:
                    pass

            # 7. Monthly Bandwidth Quota Alerts (80% & 95%)
            try:
                bw_map = storage.get_all_bw_usage()
                for n in nodes:
                    bu = bw_map.get(n["id"])
                    if not bu or bu["quota_gb"] <= 0:
                        continue
                    if bu["pct"] >= 95 and not bu["alerted_95"]:
                        storage.mark_bw_alerted(n["id"], bu["period"], "alerted_95")
                        await tg_bot.send_alert(
                            f"🚨 <b>Bandwidth Quota 95%+</b>\n<b>{html_esc(n['name'])}</b>: <b>{bu['used_gb']:.1f} / {bu['quota_gb']:.0f} GB</b> ({bu['pct']:.1f}%)"
                        )
                    elif bu["pct"] >= 80 and not bu["alerted_80"]:
                        storage.mark_bw_alerted(n["id"], bu["period"], "alerted_80")
                        await tg_bot.send_alert(
                            f"⚠️ <b>Bandwidth Quota 80%+</b>\n<b>{html_esc(n['name'])}</b>: <b>{bu['used_gb']:.1f} / {bu['quota_gb']:.0f} GB</b> ({bu['pct']:.1f}%)"
                        )
            except Exception:
                pass

            # 8. Active-Backup Port Failover (Auto-Swing & Failback)
            try:
                t_by_id = {int(t["id"]): t for t in tunnels}
                for fp in storage.list_failover_pairs():
                    if not fp.get("enabled"):
                        continue
                    fid = int(fp["id"])
                    pt = t_by_id.get(int(fp["primary_tid"]))
                    bt = t_by_id.get(int(fp["backup_tid"]))
                    if not pt or not bt:
                        continue
                    kn = node_map.get(pt.get("kharej_node_id")) or {}
                    k_pn = str(pt.get("kharej_peer_number") or pt["peer_number"])
                    kt = next((x for x in kn.get("tunnels", []) if str(x.get("num")) == k_pn), None)
                    p_bad = (kn.get("status") != "online") or (not kt) or (kt.get("state") != "Connected") or (
                        int(kt.get("probes") or 0) >= 3 and (kt.get("ping_ms") is None or float(kt.get("loss_pct") or 0) >= int(fp["loss_thresh"]))
                    )
                    if fp["active_side"] == "primary":
                        if p_bad:
                            since_b = bad_tunnel_since.setdefault(-fid, now)
                            if now - since_b >= int(fp["hold_sec"]):
                                bad_tunnel_since.pop(-fid, None)
                                await _swing_failover_pair(fid, "backup", source="auto-failover")
                        else:
                            bad_tunnel_since.pop(-fid, None)
                    else:
                        if not p_bad:
                            since_ok = bad_tunnel_since.setdefault(-100000 - fid, now)
                            if now - since_ok >= int(fp["failback_sec"]):
                                bad_tunnel_since.pop(-100000 - fid, None)
                                await _swing_failover_pair(fid, "primary", source="auto-failback")
                        else:
                            bad_tunnel_since.pop(-100000 - fid, None)
            except Exception:
                pass

            # 9. Time-Window Protocol Scheduling
            try:
                cur_h = int(time.strftime("%H"))
                for sc in storage.list_proto_schedules():
                    if not sc.get("enabled"):
                        continue
                    sh, eh = int(sc["start_hour"]), int(sc["end_hour"])
                    in_peak = (sh <= cur_h < eh) if sh < eh else (cur_h >= sh or cur_h < eh)
                    want_side = "peak" if in_peak else "offpeak"
                    if sc.get("last_applied") == want_side:
                        continue
                    want_proto = sc["peak_proto"] if in_peak else sc["offpeak_proto"]
                    tid = int(sc["tunnel_id"])
                    t_rec = db.get_paired_tunnel(tid)
                    if not t_rec:
                        continue
                    if (t_rec.get("protocol") or "").lower() != want_proto.lower():
                        await manager.switch_paired_tunnel_mode(tid, want_proto, source="scheduler")
                    await asyncio.to_thread(storage.update_schedule_applied, int(sc["id"]), want_side)
            except Exception:
                pass
        except asyncio.CancelledError:
            break
        except Exception:
            pass


@asynccontextmanager
async def lifespan(_app: FastAPI):
    try:
        storage.init_extra_tables()
        storage.dedupe_paired_tunnels()
    except Exception:
        pass
    await tg_bot.start()
    wd_task = asyncio.create_task(_watchdog_loop())
    try:
        yield
    finally:
        wd_task.cancel()
        await tg_bot.stop()


app = FastAPI(title="GRE Panel", lifespan=lifespan)
app.add_middleware(GZipMiddleware, minimum_size=500)


@app.middleware("http")
async def security_headers_middleware(request: Request, call_next):
    resp = await call_next(request)
    resp.headers.setdefault("X-Content-Type-Options", "nosniff")
    resp.headers.setdefault("X-Frame-Options", "SAMEORIGIN")
    resp.headers.setdefault("Referrer-Policy", "same-origin")
    if request.url.path == "/":
        resp.headers.setdefault(
            "Content-Security-Policy",
            "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' ws: wss:; frame-ancestors 'self'",
        )
    return resp


@app.get("/healthz")
async def healthz():
    db_ok, journal_mode = await asyncio.to_thread(storage.check_db_health)
    now = time.time()
    wd_age = round(now - _watchdog_last_ts, 1) if _watchdog_last_ts > 0 else 0.0
    wd_ok = (_watchdog_last_ts == 0.0 and (now - _panel_start_ts) < 30.0) or (wd_age < 90.0)
    ok = bool(db_ok and wd_ok)
    return {
        "ok": ok,
        "status": "ok" if ok else "degraded",
        "uptime_sec": int(now - _panel_start_ts),
        "db_ok": db_ok,
        "db_journal_mode": journal_mode,
        "watchdog_age_sec": wd_age,
        "agents_online": len(manager.sockets),
    }


def _sign_session(username: str) -> str:
    secret = db.get_setting("session_secret").encode("utf-8")
    exp = int(time.time()) + SESSION_TTL
    payload = f"{username}:{exp}"
    sig = hmac.new(secret, payload.encode("utf-8"), hashlib.sha256).hexdigest()
    return f"{payload}:{sig}"


def _verify_session(cookie_val: Optional[str]) -> Optional[str]:
    if not cookie_val:
        return None
    try:
        user, exp_str, sig = cookie_val.rsplit(":", 2)
        if int(exp_str) < int(time.time()):
            return None
        secret = db.get_setting("session_secret").encode("utf-8")
        expected = hmac.new(secret, f"{user}:{exp_str}".encode("utf-8"), hashlib.sha256).hexdigest()
        return user if hmac.compare_digest(sig, expected) else None
    except Exception:
        return None


def require_auth(request: Request) -> str:
    user = _verify_session(request.cookies.get(SESSION_COOKIE))
    if not user:
        raise HTTPException(status_code=401, detail="Not authenticated")
    return user


class LoginReq(BaseModel):
    username: str
    password: str
    totp_code: str = ""


class TotpVerifyReq(BaseModel):
    code: str


class RegisterNodeReq(BaseModel):
    join_token: str
    name: str = ""
    hostname: str = ""
    role: str = "kharej"
    public_ip: str = ""


class SettingsReq(BaseModel):
    panel_url: Optional[str] = None
    tg_bot_token: Optional[str] = None
    tg_chat_id: Optional[str] = None
    tg_alerts: Optional[bool] = None
    new_password: Optional[str] = None
    regenerate_join_token: bool = False
    alert_offline_sec: Optional[int] = None
    alert_loss_pct: Optional[int] = None
    alert_disk_pct: Optional[int] = None
    alert_cooldown_min: Optional[int] = None
    auto_heal_enabled: Optional[bool] = None
    auto_heal_loss_pct: Optional[int] = None
    auto_heal_duration_sec: Optional[int] = None
    auto_heal_failover_proto: Optional[str] = None
    daily_report_enabled: Optional[bool] = None
    daily_report_hour: Optional[int] = None
    auto_speedtest_hours: Optional[int] = None


def _static_asset_ver() -> str:
    h = hashlib.sha256()
    paths = [STATIC_DIR / "style.css", STATIC_DIR / "app.js"]
    js_dir = STATIC_DIR / "js"
    if js_dir.is_dir():
        paths.extend(sorted(js_dir.glob("*.js")))
    for p in paths:
        if p.is_file():
            st = p.stat()
            h.update(f"{p.name}:{st.st_size}:{int(st.st_mtime)}".encode("utf-8"))
    return h.hexdigest()[:10]


@app.get("/", response_class=HTMLResponse)
async def index():
    if STATIC_INDEX.is_file():
        raw = STATIC_INDEX.read_text(encoding="utf-8")
        if "__ASSET_V__" in raw:
            raw = raw.replace("__ASSET_V__", _static_asset_ver())
        return HTMLResponse(raw, headers={"Cache-Control": "no-cache"})
    return HTMLResponse("<h1>GRE Panel UI missing</h1>", status_code=500)


@app.get("/static/js/{filename}")
async def serve_static_js_module(filename: str, v: str = ""):
    if not re.match(r"^[a-zA-Z0-9_-]+\.js$", filename):
        raise HTTPException(404, "Module not found")
    p = STATIC_DIR / "js" / filename
    if not p.is_file():
        raise HTTPException(404, f"{filename} not found")
    hdrs = {"Cache-Control": "public, max-age=31536000, immutable"} if v else {"Cache-Control": "no-cache"}
    return Response(content=p.read_bytes(), media_type="application/javascript; charset=utf-8", headers=hdrs)


@app.get("/static/{filename}")
async def serve_static_asset(filename: str, v: str = ""):
    allowed = {"style.css": "text/css; charset=utf-8", "app.js": "application/javascript; charset=utf-8"}
    ctype = allowed.get(filename)
    if not ctype:
        raise HTTPException(404, "Asset not found")
    p = STATIC_DIR / filename
    if not p.is_file():
        raise HTTPException(404, f"{filename} not found")
    hdrs = {"Cache-Control": "public, max-age=31536000, immutable"} if v else {"Cache-Control": "no-cache"}
    return Response(content=p.read_bytes(), media_type=ctype, headers=hdrs)


@app.get("/dl/install-node.sh", response_class=PlainTextResponse)
async def dl_install_node():
    if not INSTALL_NODE_SH.is_file():
        raise HTTPException(404, "install-node.sh not found")
    return PlainTextResponse(INSTALL_NODE_SH.read_text(encoding="utf-8"))


@app.get("/dl/gre-agent.py", response_class=PlainTextResponse)
async def dl_agent():
    if not AGENT_PY.is_file():
        raise HTTPException(404, "gre-agent.py not found")
    return PlainTextResponse(AGENT_PY.read_text(encoding="utf-8"))


@app.get("/dl/gre-tunnel.sh", response_class=PlainTextResponse)
async def dl_gre_tunnel():
    if not GRE_TUNNEL_SH.is_file():
        raise HTTPException(404, "gre-tunnel.sh not found on panel server")
    return PlainTextResponse(GRE_TUNNEL_SH.read_text(encoding="utf-8"))


@app.post("/api/auth/login")
async def login(req: LoginReq, request: Request, response: Response):
    client_ip = (request.headers.get("x-forwarded-for") or "").split(",")[0].strip() or (request.client.host if request.client else "unknown")
    wait_sec = _check_login_rate_limit(client_ip)
    if wait_sec is not None:
        raise HTTPException(429, f"Too many failed attempts. Try again in {wait_sec}s.")

    u = db.get_setting("admin_user", "ata")
    pw_hash = db.get_setting("admin_pass_hash", "")
    if req.username != u or not verify_password(req.password, pw_hash):
        cnt, locked = _record_login_fail(client_ip)
        db.add_log("web", "login_failed", f"IP {client_ip} (user={req.username}) — attempt {cnt}{' [LOCKED 5m]' if locked else ''}", False)
        if locked:
            await tg_bot.send_alert(f"🚨 <b>Login Lockout (5 min)</b>\nIP <code>{html_esc(client_ip)}</code> failed 5 login attempts.")
        raise HTTPException(401, "Invalid username or password")

    if db.get_setting("totp_enabled", "0") == "1":
        secret = db.get_setting("totp_secret", "")
        if not req.totp_code.strip():
            return {"ok": False, "totp_required": True}
        if not _totp_verify(secret, req.totp_code):
            _record_login_fail(client_ip)
            db.add_log("web", "login_2fa_failed", f"IP {client_ip} invalid 2FA code", False)
            raise HTTPException(401, "Invalid 2FA verification code")

    _clear_login_fails(client_ip)
    response.set_cookie(key=SESSION_COOKIE, value=_sign_session(u), httponly=True, samesite="lax", max_age=SESSION_TTL)
    return {"ok": True, "username": u}


@app.post("/api/auth/logout")
async def logout(response: Response):
    response.delete_cookie(SESSION_COOKIE)
    return {"ok": True}


@app.post("/api/auth/logout-all")
async def logout_all(response: Response, _user: str = Depends(require_auth)):
    db.set_setting("session_secret", secrets.token_hex(32))
    response.delete_cookie(SESSION_COOKIE)
    db.add_log("web", "logout_all", "Rotated session secret — signed out all devices", True)
    return {"ok": True}


@app.get("/api/auth/me")
async def auth_me(request: Request):
    user = _verify_session(request.cookies.get(SESSION_COOKIE))
    return {"authenticated": bool(user), "username": user}


@app.post("/api/nodes/register")
async def register_node(req: RegisterNodeReq, request: Request):
    expected = db.get_setting("join_token")
    if not hmac.compare_digest(req.join_token.strip(), expected):
        raise HTTPException(403, "Invalid join token")
    ip = req.public_ip.strip() or (request.client.host if request.client else "")
    node = db.register_node(req.name, req.hostname, req.role, ip)
    db.add_log("agent", "register_node", f"{node['name']} ({node['role']}) {node['public_ip']}", True)
    return {"ok": True, "node_id": node["id"], "node_token": node["node_token"]}


@app.websocket("/ws/agent")
async def ws_agent(ws: WebSocket):
    token = ws.query_params.get("token", "").strip()
    node = db.get_node_by_token(token)
    if not node:
        await ws.close(code=4401)
        return
    await ws.accept()
    node_id = node["id"]
    await manager.attach(node_id, ws)
    try:
        while True:
            msg = await ws.receive_json()
            mtype = msg.get("type")
            if mtype == "heartbeat":
                m_dict = msg.get("metrics") or {}
                db.update_node_heartbeat(
                    node_id=node_id,
                    public_ip=msg.get("public_ip") or None,
                    metrics=m_dict,
                    tunnels=msg.get("tunnels") or [],
                )
                try:
                    rx_t = int(m_dict.get("rx_bytes_total") or 0)
                    tx_t = int(m_dict.get("tx_bytes_total") or 0)
                    if rx_t > 0 or tx_t > 0:
                        await asyncio.to_thread(storage.update_node_bw_usage, node_id, rx_t, tx_t)
                except Exception:
                    pass
                paired_changed = False
                try:
                    if manager._creating_tunnels == 0:
                        paired_changed = bool(db.auto_pair_discovered_tunnels())
                except Exception:
                    pass
                if paired_changed:
                    schedule_ui_broadcast()
                else:
                    await broadcast_node_tick(node_id, msg.get("public_ip") or None, m_dict, msg.get("tunnels") or [])
            elif mtype == "rpc_result":
                req_id = msg.get("id", "")
                if req_id:
                    manager.resolve_rpc(req_id, msg)
            elif mtype in ("stream_chunk", "stream_end"):
                sid = str(msg.get("stream_id", ""))
                bws = _console_streams.get(sid)
                if bws:
                    try:
                        await bws.send_json(msg)
                    except Exception:
                        _console_streams.pop(sid, None)
    except WebSocketDisconnect:
        pass
    except Exception:
        pass
    finally:
        await manager.detach(node_id, ws)


@app.websocket("/ws/ui")
async def ws_ui(ws: WebSocket):
    user = _verify_session(ws.cookies.get(SESSION_COOKIE))
    if not user:
        await ws.close(code=4401)
        return
    await ws.accept()
    _ui_sockets.add(ws)
    try:
        full = await asyncio.to_thread(_build_overview_payload)
        await ws.send_json({"type": "overview", "data": full})
        while True:
            txt = await ws.receive_text()
            if txt == "ping":
                await ws.send_text("pong")
    except WebSocketDisconnect:
        pass
    except Exception:
        pass
    finally:
        _ui_sockets.discard(ws)


@app.websocket("/ws/console/{node_id}")
async def ws_console(ws: WebSocket, node_id: str):
    user = _verify_session(ws.cookies.get(SESSION_COOKIE))
    if not user:
        await ws.close(code=4401)
        return
    await ws.accept()
    active_sid = ""
    try:
        while True:
            msg = await ws.receive_json()
            mtype = msg.get("type")
            agent_ws = manager.sockets.get(node_id)
            if not agent_ws:
                await ws.send_json({"type": "stream_chunk", "data": "\n[Server agent is offline]\n"})
                await ws.send_json({"type": "stream_end", "code": -1})
                continue
            if mtype == "start":
                cmd = str(msg.get("command", "")).strip()
                if not cmd:
                    continue
                if active_sid:
                    _console_streams.pop(active_sid, None)
                    try:
                        await agent_ws.send_json({"type": "stream_kill", "stream_id": active_sid})
                    except Exception:
                        pass
                active_sid = secrets.token_hex(8)
                _console_streams[active_sid] = ws
                tmo = max(10, min(300, int(msg.get("timeout", 120) or 120)))
                n = db.get_node(node_id) or {"name": node_id}
                db.add_log("web", "console_stream", f"{n['name']}: {cmd[:90]}", True)
                await agent_ws.send_json({"type": "stream_start", "stream_id": active_sid, "command": cmd, "timeout": tmo})
            elif mtype == "kill" and active_sid:
                try:
                    await agent_ws.send_json({"type": "stream_kill", "stream_id": active_sid})
                except Exception:
                    pass
    except WebSocketDisconnect:
        pass
    except Exception:
        pass
    finally:
        if active_sid:
            _console_streams.pop(active_sid, None)
            agent_ws = manager.sockets.get(node_id)
            if agent_ws:
                try:
                    await agent_ws.send_json({"type": "stream_kill", "stream_id": active_sid})
                except Exception:
                    pass


@app.get("/api/overview")
async def api_overview(request: Request, _user: str = Depends(require_auth)):
    try:
        if manager._creating_tunnels == 0:
            db.auto_pair_discovered_tunnels()
    except Exception:
        pass
    return await asyncio.to_thread(_build_overview_payload, str(request.base_url))


@app.get("/api/settings")
async def api_get_settings(_user: str = Depends(require_auth)):
    return {
        "panel_url": db.get_setting("panel_url"),
        "join_token": db.get_setting("join_token"),
        "tg_bot_token": db.get_setting("tg_bot_token"),
        "tg_chat_id": db.get_setting("tg_chat_id"),
        "tg_alerts": db.get_setting("tg_alerts", "1") == "1",
        "alert_offline_sec": _get_setting_int("alert_offline_sec", 45, 15, 600),
        "alert_loss_pct": _get_setting_int("alert_loss_pct", 25, 5, 100),
        "alert_disk_pct": _get_setting_int("alert_disk_pct", 90, 50, 99),
        "alert_cooldown_min": _get_setting_int("alert_cooldown_min", 15, 1, 1440),
        "auto_heal_enabled": db.get_setting("auto_heal_enabled", "0") == "1",
        "auto_heal_loss_pct": _get_setting_int("auto_heal_loss_pct", 30, 10, 100),
        "auto_heal_duration_sec": _get_setting_int("auto_heal_duration_sec", 60, 20, 600),
        "auto_heal_failover_proto": db.get_setting("auto_heal_failover_proto", ""),
        "daily_report_enabled": db.get_setting("daily_report_enabled", "0") == "1",
        "daily_report_hour": _get_setting_int("daily_report_hour", 9, 0, 23),
        "auto_speedtest_hours": _get_setting_int("auto_speedtest_hours", 0, 0, 168),
        "totp_enabled": db.get_setting("totp_enabled", "0") == "1",
    }


@app.post("/api/settings")
async def api_save_settings(req: SettingsReq, _user: str = Depends(require_auth)):
    if req.panel_url is not None:
        db.set_setting("panel_url", req.panel_url.strip().rstrip("/"))
    if req.tg_bot_token is not None:
        db.set_setting("tg_bot_token", req.tg_bot_token.strip())
    if req.tg_chat_id is not None:
        db.set_setting("tg_chat_id", req.tg_chat_id.strip())
    if req.tg_alerts is not None:
        db.set_setting("tg_alerts", "1" if req.tg_alerts else "0")
    if req.new_password and len(req.new_password) >= 3:
        db.set_setting("admin_pass_hash", hash_password(req.new_password))
    if req.regenerate_join_token:
        db.set_setting("join_token", secrets.token_hex(20))
    if req.alert_offline_sec is not None:
        db.set_setting("alert_offline_sec", str(max(15, min(600, req.alert_offline_sec))))
    if req.alert_loss_pct is not None:
        db.set_setting("alert_loss_pct", str(max(5, min(100, req.alert_loss_pct))))
    if req.alert_disk_pct is not None:
        db.set_setting("alert_disk_pct", str(max(50, min(99, req.alert_disk_pct))))
    if req.alert_cooldown_min is not None:
        db.set_setting("alert_cooldown_min", str(max(1, min(1440, req.alert_cooldown_min))))
    if req.auto_heal_enabled is not None:
        db.set_setting("auto_heal_enabled", "1" if req.auto_heal_enabled else "0")
    if req.auto_heal_loss_pct is not None:
        db.set_setting("auto_heal_loss_pct", str(max(10, min(100, req.auto_heal_loss_pct))))
    if req.auto_heal_duration_sec is not None:
        db.set_setting("auto_heal_duration_sec", str(max(20, min(600, req.auto_heal_duration_sec))))
    if req.auto_heal_failover_proto is not None:
        fp = req.auto_heal_failover_proto.strip().lower()
        db.set_setting("auto_heal_failover_proto", fp if fp in VALID_MODES else "")
    if req.daily_report_enabled is not None:
        db.set_setting("daily_report_enabled", "1" if req.daily_report_enabled else "0")
    if req.daily_report_hour is not None:
        db.set_setting("daily_report_hour", str(max(0, min(23, req.daily_report_hour))))
    if req.auto_speedtest_hours is not None:
        db.set_setting("auto_speedtest_hours", str(max(0, min(168, req.auto_speedtest_hours))))
    db.add_log("web", "update_settings", "Settings saved", True)
    schedule_ui_broadcast()
    return {"ok": True, "join_token": db.get_setting("join_token")}


@app.post("/api/settings/test-telegram")
async def api_test_telegram(_user: str = Depends(require_auth)):
    token = (db.get_setting("tg_bot_token", "") or "").strip()
    chat_id = (db.get_setting("tg_chat_id", "") or "").strip()
    if not token or not chat_id:
        raise HTTPException(400, "Save both Telegram Bot Token and Admin Chat ID first.")
    import urllib.request as _ureq
    payload = json.dumps({
        "chat_id": chat_id,
        "text": "✅ <b>GRE Panel</b>\nTest alert received successfully!",
        "parse_mode": "HTML",
    }).encode("utf-8")
    url = f"https://api.telegram.org/bot{token}/sendMessage"

    def _send():
        req = _ureq.Request(url, data=payload, headers={"Content-Type": "application/json"}, method="POST")
        with _ureq.urlopen(req, timeout=12) as resp:
            return json.loads(resp.read().decode("utf-8"))

    try:
        res = await asyncio.to_thread(_send)
        if not res.get("ok"):
            raise HTTPException(502, res.get("description") or "Telegram API rejected the message.")
        db.add_log("web", "test_telegram", f"Sent test message to {chat_id}", True)
        return {"ok": True, "message": "Test message sent to Telegram."}
    except HTTPException:
        raise
    except Exception as exc:
        db.add_log("web", "test_telegram", str(exc)[:180], False)
        raise HTTPException(502, f"Telegram send failed: {exc}")


# Mount modular feature routers
app.include_router(build_nodes_router(db, manager, require_auth, schedule_ui_broadcast))
app.include_router(build_tunnels_router(db, manager, require_auth, schedule_ui_broadcast))
app.include_router(build_automation_router(db, require_auth, schedule_ui_broadcast, _swing_failover_pair, VALID_MODES, GRE_TUNNEL_SH, AGENT_PY))
