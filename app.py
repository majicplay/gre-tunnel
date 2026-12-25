import asyncio
import base64
import struct
import csv
import io
import hashlib
import hmac
import json
import os
import random
import re
import secrets
import sqlite3
import subprocess
import tempfile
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

BASE_DIR = Path(__file__).resolve().parent
ROOT_DIR = BASE_DIR.parent
STATIC_INDEX = BASE_DIR / "static" / "index.html"
GRE_TUNNEL_SH = Path(os.environ.get("GRE_TUNNEL_SH", str(ROOT_DIR / "gre-tunnel.sh")))
AGENT_PY = ROOT_DIR / "agent" / "gre-agent.py"
INSTALL_NODE_SH = ROOT_DIR / "install-node.sh"

SESSION_COOKIE = "gre_panel_session"
SESSION_TTL = 86400 * 7
NAME_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9 _.-]{0,31}$")

db = Database()


def _get_db_path() -> str:
    for attr in ("db_path", "path", "filename"):
        val = getattr(db, attr, None)
        if val:
            return str(val)
    return os.environ.get("GRE_PANEL_DB", "/var/lib/gre-panel/panel.db")


def _sync_paired_tunnel_names(node_id: Optional[str] = None) -> int:
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        return 0
    conn = sqlite3.connect(db_path, timeout=10)
    try:
        cur = conn.cursor()
        if node_id:
            cur.execute(
                '''
                UPDATE paired_tunnels
                SET name = COALESCE((SELECT name FROM nodes WHERE id = paired_tunnels.kharej_node_id), '?')
                           || ' - ' ||
                           COALESCE((SELECT name FROM nodes WHERE id = paired_tunnels.iran_node_id), '?')
                WHERE kharej_node_id = ? OR iran_node_id = ?
                ''',
                (node_id, node_id),
            )
        else:
            cur.execute(
                '''
                UPDATE paired_tunnels
                SET name = COALESCE((SELECT name FROM nodes WHERE id = paired_tunnels.kharej_node_id), '?')
                           || ' - ' ||
                           COALESCE((SELECT name FROM nodes WHERE id = paired_tunnels.iran_node_id), '?')
                WHERE kharej_node_id IS NOT NULL AND iran_node_id IS NOT NULL
                '''
            )
        changed = cur.rowcount or 0
        conn.commit()
        return changed
    finally:
        conn.close()


def _rename_paired_tunnel(tid: int, new_name: str) -> bool:
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        return False
    conn = sqlite3.connect(db_path, timeout=10)
    try:
        cur = conn.cursor()
        cur.execute("UPDATE paired_tunnels SET name = ? WHERE id = ?", (new_name, tid))
        ok = (cur.rowcount or 0) > 0
        conn.commit()
        return ok
    finally:
        conn.close()

def _dedupe_paired_tunnels(db_path_override: Optional[str] = None) -> int:
    """Remove duplicate paired_tunnels rows pointing to the same Kharej/Iran peer pair, keeping the newest."""
    db_path = db_path_override or _get_db_path()
    if not os.path.isfile(db_path):
        return 0
    conn = sqlite3.connect(db_path, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        cols = {r["name"] for r in conn.execute("PRAGMA table_info(paired_tunnels)").fetchall()}
        has_side_pn = "kharej_peer_number" in cols and "iran_peer_number" in cols
        rows = conn.execute("SELECT * FROM paired_tunnels ORDER BY id DESC").fetchall()
        seen = set()
        drop_ids = []
        for r in rows:
            k_pn = int((r["kharej_peer_number"] if has_side_pn else 0) or r["peer_number"])
            i_pn = int((r["iran_peer_number"] if has_side_pn else 0) or r["peer_number"])
            key = (r["kharej_node_id"], r["iran_node_id"], k_pn, i_pn)
            if key in seen:
                drop_ids.append(r["id"])
            else:
                seen.add(key)
        if drop_ids:
            conn.executemany("DELETE FROM paired_tunnels WHERE id = ?", [(i,) for i in drop_ids])
            conn.commit()
        return len(drop_ids)
    finally:
        conn.close()


def _remove_existing_paired_slot(kharej_node_id: str, iran_node_id: str, peer_num: int) -> None:
    """Clear any auto-paired row for this exact slot before saving an explicit create_paired_tunnel record."""
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        return
    conn = sqlite3.connect(db_path, timeout=10)
    try:
        cols = {r[1] for r in conn.execute("PRAGMA table_info(paired_tunnels)").fetchall()}
        if "kharej_peer_number" in cols and "iran_peer_number" in cols:
            conn.execute(
                """
                DELETE FROM paired_tunnels
                WHERE kharej_node_id = ? AND iran_node_id = ?
                  AND (peer_number = ? OR (kharej_peer_number = ? AND iran_peer_number = ?))
                """,
                (kharej_node_id, iran_node_id, peer_num, peer_num, peer_num),
            )
        else:
            conn.execute(
                "DELETE FROM paired_tunnels WHERE kharej_node_id = ? AND iran_node_id = ? AND peer_number = ?",
                (kharej_node_id, iran_node_id, peer_num),
            )
        conn.commit()
    finally:
        conn.close()


def _init_extra_tables() -> None:
    db_path = _get_db_path()
    if not db_path:
        return
    os.makedirs(os.path.dirname(db_path) or ".", exist_ok=True)
    conn = sqlite3.connect(db_path, timeout=10)
    try:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS node_history (
                ts INTEGER NOT NULL,
                node_id TEXT NOT NULL,
                cpu REAL DEFAULT 0,
                ram REAL DEFAULT 0,
                rx REAL DEFAULT 0,
                tx REAL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_node_hist_nid_ts ON node_history(node_id, ts);

            CREATE TABLE IF NOT EXISTS tunnel_history (
                ts INTEGER NOT NULL,
                tunnel_id INTEGER NOT NULL,
                ping_ms REAL,
                loss_pct REAL DEFAULT 0,
                rx REAL DEFAULT 0,
                tx REAL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_tun_hist_tid_ts ON tunnel_history(tunnel_id, ts);

            CREATE TABLE IF NOT EXISTS speedtest_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts INTEGER NOT NULL,
                tunnel_id INTEGER NOT NULL,
                dl_mbps REAL,
                ul_mbps REAL,
                ping_ms REAL,
                jitter_ms REAL,
                loss_pct REAL,
                protocol TEXT DEFAULT '',
                raw TEXT DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS idx_st_hist_tid_ts ON speedtest_history(tunnel_id, ts);

            CREATE TABLE IF NOT EXISTS port_profiles (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT UNIQUE NOT NULL,
                proto TEXT NOT NULL DEFAULT 'both',
                ports TEXT NOT NULL,
                peer_port TEXT DEFAULT ''
            );

            CREATE TABLE IF NOT EXISTS node_meta (
                node_id TEXT PRIMARY KEY,
                provider TEXT DEFAULT '',
                cost TEXT DEFAULT '',
                renewal_date TEXT DEFAULT '',
                notes TEXT DEFAULT '',
                bw_quota_gb REAL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS node_bw_usage (
                node_id TEXT NOT NULL,
                period TEXT NOT NULL,
                bytes_used INTEGER DEFAULT 0,
                last_rx INTEGER DEFAULT 0,
                last_tx INTEGER DEFAULT 0,
                alerted_80 INTEGER DEFAULT 0,
                alerted_95 INTEGER DEFAULT 0,
                PRIMARY KEY (node_id, period)
            );

            CREATE TABLE IF NOT EXISTS failover_pairs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT DEFAULT '',
                primary_tid INTEGER NOT NULL,
                backup_tid INTEGER NOT NULL,
                loss_thresh INTEGER DEFAULT 30,
                hold_sec INTEGER DEFAULT 60,
                failback_sec INTEGER DEFAULT 300,
                active_side TEXT DEFAULT 'primary',
                enabled INTEGER DEFAULT 1,
                last_switch_ts INTEGER DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS proto_schedules (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                tunnel_id INTEGER NOT NULL,
                peak_proto TEXT NOT NULL,
                offpeak_proto TEXT NOT NULL,
                start_hour INTEGER NOT NULL DEFAULT 20,
                end_hour INTEGER NOT NULL DEFAULT 0,
                enabled INTEGER DEFAULT 1,
                last_applied TEXT DEFAULT ''
            );

            """
        )
        cols_nm = {r[1] for r in conn.execute("PRAGMA table_info(node_meta)").fetchall()}
        if "bw_quota_gb" not in cols_nm:
            conn.execute("ALTER TABLE node_meta ADD COLUMN bw_quota_gb REAL DEFAULT 0")
        # Seed helpful default profiles only if empty
        cnt = conn.execute("SELECT COUNT(*) FROM port_profiles").fetchone()[0]
        if cnt == 0:
            conn.executemany(
                "INSERT OR IGNORE INTO port_profiles(name, proto, ports, peer_port) VALUES(?, ?, ?, ?)",
                [
                    ("Xray / TLS (443, 8443, 2053)", "tcp", "443,8443,2053", ""),
                    ("HTTPS + QUIC (443)", "both", "443", ""),
                    ("WireGuard (51820)", "udp", "51820", ""),
                    ("L2TP / IPsec (500, 4500)", "udp", "500,4500", ""),
                    ("Gaming Range (20000-20100)", "both", "20000-20100", ""),
                ],
            )
        conn.commit()
    finally:
        conn.close()


def _parse_float_pct(val: Any) -> float:
    try:
        return float(str(val or "0").replace("%", "").strip())
    except Exception:
        return 0.0


def _record_metrics_snapshot(nodes: List[Dict[str, Any]], tunnels: List[Dict[str, Any]]) -> None:
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        return
    now = int(time.time())
    cutoff = now - 86400
    node_map = {n["id"]: n for n in nodes}
    node_rows = []
    for n in nodes:
        if n.get("status") != "online":
            continue
        m = n.get("metrics") or {}
        node_rows.append((
            now,
            n["id"],
            _parse_float_pct(m.get("cpu")),
            _parse_float_pct(m.get("ram_pct")),
            _parse_float_pct(m.get("rx_mbps")),
            _parse_float_pct(m.get("tx_mbps")),
        ))

    tun_rows = []
    for t in tunnels:
        kn = node_map.get(t.get("kharej_node_id"))
        in_ = node_map.get(t.get("iran_node_id"))
        k_pn = str(t.get("kharej_peer_number") or t.get("peer_number"))
        i_pn = str(t.get("iran_peer_number") or t.get("peer_number"))
        kt = next((x for x in (kn or {}).get("tunnels", []) if str(x.get("num")) == k_pn), None)
        it = next((x for x in (in_ or {}).get("tunnels", []) if str(x.get("num")) == i_pn), None)
        # From user/Iran perspective: Iran RX = Download, Iran TX = Upload (Kharej is the opposite)
        if it and ("rx_mbps" in it or "rx_bytes" in it):
            rx = _parse_float_pct(it.get("rx_mbps"))
            tx = _parse_float_pct(it.get("tx_mbps"))
        elif kt and ("rx_mbps" in kt or "rx_bytes" in kt):
            rx = _parse_float_pct(kt.get("tx_mbps"))
            tx = _parse_float_pct(kt.get("rx_mbps"))
        else:
            rx = tx = 0.0
        ref = it or kt or {}
        pref = kt if (kt and (kt.get("probes") or 0) > 0) else (it if (it and (it.get("probes") or 0) > 0) else ref)
        ping_ms = pref.get("ping_ms")
        loss_pct = pref.get("loss_pct") if pref.get("loss_pct") is not None else (0.0 if ping_ms is not None else 100.0)
        tun_rows.append((now, int(t["id"]), float(ping_ms) if ping_ms is not None else None, float(loss_pct), rx, tx))

    conn = sqlite3.connect(db_path, timeout=10)
    try:
        if node_rows:
            conn.executemany("INSERT INTO node_history(ts, node_id, cpu, ram, rx, tx) VALUES(?,?,?,?,?,?)", node_rows)
        if tun_rows:
            conn.executemany("INSERT INTO tunnel_history(ts, tunnel_id, ping_ms, loss_pct, rx, tx) VALUES(?,?,?,?,?,?)", tun_rows)
        conn.execute("DELETE FROM node_history WHERE ts < ?", (cutoff,))
        conn.execute("DELETE FROM tunnel_history WHERE ts < ?", (cutoff,))
        conn.commit()
    finally:
        conn.close()


def _parse_speedtest_metrics(raw: str) -> Dict[str, Optional[float]]:
    clean = re.sub(r"\x1b\[[0-9;]*[a-zA-Z]", "", raw or "")
    def _to_mbps(m: Optional[re.Match]) -> Optional[float]:
        if not m:
            return None
        v = float(m.group(1))
        u = (m.group(2) or "Mbps").lower()
        if u.startswith("g"):
            v *= 1000.0
        elif u.startswith("k"):
            v /= 1000.0
        return round(v, 1)
    dl = _to_mbps(re.search(r"Download\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*(Mbits/sec|Mbps|Gbits/sec|Gbps|Kbits/sec|Kbps)?", clean, re.I))
    ul = _to_mbps(re.search(r"Upload\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*(Mbits/sec|Mbps|Gbits/sec|Gbps|Kbits/sec|Kbps)?", clean, re.I))
    pm = re.search(r"Ping\s*:\s*min\s+[0-9.]+\s*ms\s*/\s*avg\s+([0-9.]+)\s*ms", clean, re.I)
    jm = re.search(r"Jitter\s*:\s*([0-9.]+)\s*ms", clean, re.I)
    lm = re.search(r"Packet\s+loss\s*:\s*([0-9.]+)%", clean, re.I)
    return {
        "dl_mbps": dl,
        "ul_mbps": ul,
        "ping_ms": round(float(pm.group(1)), 1) if pm else None,
        "jitter_ms": round(float(jm.group(1)), 1) if jm else None,
        "loss_pct": round(float(lm.group(1)), 1) if lm else None,
    }


def _save_speedtest_result(tid: int, protocol: str, raw: str) -> Dict[str, Any]:
    parsed = _parse_speedtest_metrics(raw)
    db_path = _get_db_path()
    if os.path.isfile(db_path) and (parsed["dl_mbps"] is not None or parsed["ul_mbps"] is not None):
        conn = sqlite3.connect(db_path, timeout=10)
        try:
            conn.execute(
                """
                INSERT INTO speedtest_history(ts, tunnel_id, dl_mbps, ul_mbps, ping_ms, jitter_ms, loss_pct, protocol, raw)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    int(time.time()),
                    int(tid),
                    parsed["dl_mbps"],
                    parsed["ul_mbps"],
                    parsed["ping_ms"],
                    parsed["jitter_ms"],
                    parsed["loss_pct"],
                    protocol or "",
                    (raw or "")[:4000],
                ),
            )
            conn.commit()
        finally:
            conn.close()
    return parsed


def _get_setting_int(key: str, default: int, lo: int, hi: int) -> int:
    try:
        v = int(float(db.get_setting(key, str(default))))
        return max(lo, min(hi, v))
    except Exception:
        return default



def _get_all_node_meta() -> Dict[str, Dict[str, str]]:
    _init_extra_tables()
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        return {}
    conn = sqlite3.connect(db_path, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        rows = conn.execute("SELECT node_id, provider, cost, renewal_date, notes, COALESCE(bw_quota_gb, 0) AS bw_quota_gb FROM node_meta").fetchall()
        return {
            r["node_id"]: {
                "provider": r["provider"] or "",
                "cost": r["cost"] or "",
                "renewal_date": r["renewal_date"] or "",
                "notes": r["notes"] or "",
                "bw_quota_gb": float(r["bw_quota_gb"] or 0),
            }
            for r in rows
        }
    finally:
        conn.close()


def _set_node_meta(node_id: str, provider: str, cost: str, renewal_date: str, notes: str, bw_quota_gb: float = 0.0) -> None:
    _init_extra_tables()
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute(
            "INSERT OR REPLACE INTO node_meta(node_id, provider, cost, renewal_date, notes, bw_quota_gb) VALUES(?,?,?,?,?,?)",
            (node_id, provider[:60], cost[:40], renewal_date[:20], notes[:400], max(0.0, float(bw_quota_gb or 0))),
        )
        conn.commit()
    finally:
        conn.close()


def _compute_uptime_24h() -> Dict[str, Dict[str, float]]:
    """Compute 24h SLA uptime % for nodes (based on sample density over observed span) and tunnels (non-100% loss samples)."""
    _init_extra_tables()
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        return {"nodes": {}, "tunnels": {}}
    now = int(time.time())
    since = now - 86400
    conn = sqlite3.connect(db_path, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        node_up: Dict[str, float] = {}
        for r in conn.execute(
            "SELECT node_id, COUNT(*) AS cnt, MIN(ts) AS min_ts FROM node_history WHERE ts >= ? GROUP BY node_id",
            (since,),
        ).fetchall():
            span = max(30, now - int(r["min_ts"] or now))
            expected = max(1.0, span / 30.0)
            pct = min(100.0, round((int(r["cnt"]) / expected) * 100.0, 1))
            node_up[r["node_id"]] = pct

        tun_up: Dict[str, float] = {}
        for r in conn.execute(
            """
            SELECT tunnel_id,
                   COUNT(*) AS tot,
                   SUM(CASE WHEN ping_ms IS NOT NULL AND COALESCE(loss_pct, 0) < 50 THEN 1 ELSE 0 END) AS ok_cnt
            FROM tunnel_history
            WHERE ts >= ?
            GROUP BY tunnel_id
            """,
            (since,),
        ).fetchall():
            tot = int(r["tot"] or 0)
            if tot > 0:
                tun_up[str(r["tunnel_id"])] = round((int(r["ok_cnt"] or 0) / tot) * 100.0, 1)
        return {"nodes": node_up, "tunnels": tun_up}
    finally:
        conn.close()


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


# Live Browser WebSocket Hub (debounced overview pushes)
_ui_sockets: set = set()
_ui_broadcast_pending = False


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
        "logs": db.list_logs(100),
        "panel_url": panel_url,
        "join_token": join_token,
        "protocols": list(VALID_MODES),
        "tg_configured": bool(db.get_setting("tg_bot_token") and db.get_setting("tg_chat_id")),
        "tg_error": getattr(tg_bot, "last_error", ""),
        "panel_versions": {
            "agent_sha": _file_meta(AGENT_PY).get("sha256", ""),
            "script_sha": _file_meta(GRE_TUNNEL_SH).get("sha256", ""),
        },
        "node_meta": _get_all_node_meta(),
        "uptime_24h": _compute_uptime_24h(),
        "totp_enabled": db.get_setting("totp_enabled", "0") == "1",
        "bw_usage": _get_all_bw_usage(),
        "failover_pairs": _list_failover_pairs(),
        "schedules": _list_proto_schedules(),
    }


async def _broadcast_ui_debounced():
    global _ui_broadcast_pending
    if _ui_broadcast_pending or not _ui_sockets:
        return
    _ui_broadcast_pending = True
    try:
        await asyncio.sleep(1.5)
        if not _ui_sockets:
            return
        payload = {"type": "overview", "data": _build_overview_payload()}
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



def _current_billing_period(renewal_date: str = "") -> str:
    import datetime as _dt
    today = _dt.date.today()
    day = 1
    if renewal_date:
        try:
            day = max(1, min(28, _dt.date.fromisoformat(renewal_date.strip()).day))
        except Exception:
            day = 1
    if today.day >= day:
        return f"{today.year:04d}-{today.month:02d}-{day:02d}"
    first = today.replace(day=1) - _dt.timedelta(days=1)
    return f"{first.year:04d}-{first.month:02d}-{day:02d}"


def _update_node_bw_usage(node_id: str, rx_total: int, tx_total: int) -> None:
    if rx_total <= 0 and tx_total <= 0:
        return
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        return
    meta = _get_all_node_meta().get(node_id) or {}
    period = _current_billing_period(meta.get("renewal_date", ""))
    conn = sqlite3.connect(db_path, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        row = conn.execute(
            "SELECT bytes_used, last_rx, last_tx FROM node_bw_usage WHERE node_id = ? AND period = ?",
            (node_id, period),
        ).fetchone()
        if not row:
            conn.execute(
                "INSERT INTO node_bw_usage(node_id, period, bytes_used, last_rx, last_tx) VALUES(?,?,?,?,?)",
                (node_id, period, 0, rx_total, tx_total),
            )
        else:
            prev_rx = int(row["last_rx"] or 0)
            prev_tx = int(row["last_tx"] or 0)
            d_rx = (rx_total - prev_rx) if rx_total >= prev_rx else rx_total
            d_tx = (tx_total - prev_tx) if tx_total >= prev_tx else tx_total
            # Guard against huge bogus jumps (>100GB in a single 5s tick)
            delta = max(0, d_rx) + max(0, d_tx)
            if delta > 100 * (1024 ** 3):
                delta = 0
            new_used = int(row["bytes_used"] or 0) + delta
            conn.execute(
                "UPDATE node_bw_usage SET bytes_used = ?, last_rx = ?, last_tx = ? WHERE node_id = ? AND period = ?",
                (new_used, rx_total, tx_total, node_id, period),
            )
        conn.commit()
    finally:
        conn.close()


def _get_all_bw_usage() -> Dict[str, Dict[str, Any]]:
    _init_extra_tables()
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        return {}
    meta_map = _get_all_node_meta()
    conn = sqlite3.connect(db_path, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        rows = conn.execute("SELECT * FROM node_bw_usage").fetchall()
        by_key = {(r["node_id"], r["period"]): dict(r) for r in rows}
        out: Dict[str, Dict[str, Any]] = {}
        all_nids = set(meta_map.keys()) | {r["node_id"] for r in rows}
        for nid in all_nids:
            m = meta_map.get(nid) or {}
            per = _current_billing_period(m.get("renewal_date", ""))
            r = by_key.get((nid, per)) or {}
            used_gb = round(int(r.get("bytes_used") or 0) / (1024 ** 3), 2)
            quota_gb = float(m.get("bw_quota_gb") or 0)
            pct = round(min(100.0, (used_gb / quota_gb) * 100.0), 1) if quota_gb > 0 else 0.0
            out[nid] = {
                "period": per,
                "used_gb": used_gb,
                "quota_gb": quota_gb,
                "pct": pct,
                "alerted_80": int(r.get("alerted_80") or 0),
                "alerted_95": int(r.get("alerted_95") or 0),
            }
        return out
    finally:
        conn.close()


def _mark_bw_alerted(node_id: str, period: str, col: str) -> None:
    if col not in ("alerted_80", "alerted_95"):
        return
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute(f"UPDATE node_bw_usage SET {col} = 1 WHERE node_id = ? AND period = ?", (node_id, period))
        conn.commit()
    finally:
        conn.close()


def _list_failover_pairs() -> List[Dict[str, Any]]:
    _init_extra_tables()
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        return [dict(r) for r in conn.execute("SELECT * FROM failover_pairs ORDER BY id ASC").fetchall()]
    finally:
        conn.close()


def _list_proto_schedules() -> List[Dict[str, Any]]:
    _init_extra_tables()
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        return [dict(r) for r in conn.execute("SELECT * FROM proto_schedules ORDER BY id ASC").fetchall()]
    finally:
        conn.close()


def _parse_port_rules_py(raw: str) -> List[Dict[str, str]]:
    rules: List[Dict[str, str]] = []
    seen = set()
    clean = re.sub(r"\x1b\[[0-9;]*[a-zA-Z]", "", raw or "")
    for line in clean.splitlines():
        l = line.strip()
        if not l or l.startswith("#"):
            continue
        m = re.match(r"^\d+\s+(tcp|udp|both)\s+([^\s:]+):(\d{1,5}(?:-\d{1,5})?)\s+([^\s]+)\s+(.+)$", l, re.I)
        if m:
            proto, listen_ip, ports = m.group(1).lower(), m.group(2), m.group(3)
            k = (proto, listen_ip, ports)
            if k not in seen:
                seen.add(k)
                rules.append({"proto": proto, "listen_ip": listen_ip, "ports": ports})
    return rules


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
        await asyncio.get_running_loop().run_in_executor(None, _post)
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
            _sync_paired_tunnel_names(node_id)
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
            "setup_monitoring", "telegram_report",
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
                _remove_existing_paired_slot(kharej_node_id, iran_node_id, peer_num)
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
                    _save_speedtest_result(tid, t.get("protocol", ""), out)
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
        k_pn = t.get("kharej_peer_number") or t["peer_number"]
        i_pn = t.get("iran_peer_number") or t["peer_number"]
        pn = k_pn
        (k_ok, k_out, _), (i_ok, i_out, _) = await asyncio.gather(
            self.send_rpc(t["kharej_node_id"], "switch_mode", {"peer_number": k_pn, "mode": mode}, timeout=50.0),
            self.send_rpc(t["iran_node_id"], "switch_mode", {"peer_number": i_pn, "mode": mode}, timeout=50.0),
        )
        ok = k_ok and i_ok
        if ok:
            self.db.update_paired_tunnel_protocol(tid, mode)
        out = f"[Kharej] {k_out or ('OK' if k_ok else 'Failed')}\n[Iran] {i_out or ('OK' if i_ok else 'Failed')}"
        self.db.add_log(source, "switch_mode", f"#{pn} -> {mode.upper()}", ok)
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
                m = _parse_speedtest_metrics(st_out or "")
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
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        row = conn.execute("SELECT * FROM failover_pairs WHERE id = ?", (fid,)).fetchone()
    finally:
        conn.close()
    if not row:
        return False, "Failover pair not found."
    pair = dict(row)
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
    rules = _parse_port_rules_py(raw_ports) if ok_l else []
    moved = 0
    for r in rules:
        await manager.port_rule(src_ir_nid, "port-remove", src_ir_pn, r["proto"], r["listen_ip"], r["ports"], "", source=source)
        ok_a, _ = await manager.port_rule(dst_ir_nid, "port-add", dst_ir_pn, r["proto"], dst_ir_ip, r["ports"], "", source=source)
        if ok_a:
            moved += 1

    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute(
            "UPDATE failover_pairs SET active_side = ?, last_switch_ts = ? WHERE id = ?",
            (target_side, int(time.time()), fid),
        )
        conn.commit()
    finally:
        conn.close()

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
    alerted_offline = set()
    alert_cooldowns: Dict[str, float] = {}
    bad_tunnel_since: Dict[int, float] = {}
    heal_stage: Dict[int, int] = {}
    last_hist_ts = 0.0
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
                        disk_p = _parse_float_pct((n.get("metrics") or {}).get("disk_pct"))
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
                    _record_metrics_snapshot(nodes, tunnels)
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
                    meta_map = _get_all_node_meta()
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
                bw_map = _get_all_bw_usage()
                for n in nodes:
                    bu = bw_map.get(n["id"])
                    if not bu or bu["quota_gb"] <= 0:
                        continue
                    if bu["pct"] >= 95 and not bu["alerted_95"]:
                        _mark_bw_alerted(n["id"], bu["period"], "alerted_95")
                        await tg_bot.send_alert(
                            f"🚨 <b>Bandwidth Quota 95%+</b>\n<b>{html_esc(n['name'])}</b>: <b>{bu['used_gb']:.1f} / {bu['quota_gb']:.0f} GB</b> ({bu['pct']:.1f}%)"
                        )
                    elif bu["pct"] >= 80 and not bu["alerted_80"]:
                        _mark_bw_alerted(n["id"], bu["period"], "alerted_80")
                        await tg_bot.send_alert(
                            f"⚠️ <b>Bandwidth Quota 80%+</b>\n<b>{html_esc(n['name'])}</b>: <b>{bu['used_gb']:.1f} / {bu['quota_gb']:.0f} GB</b> ({bu['pct']:.1f}%)"
                        )
            except Exception:
                pass

            # 8. Active-Backup Port Failover (Auto-Swing & Failback)
            try:
                t_by_id = {int(t["id"]): t for t in tunnels}
                for fp in _list_failover_pairs():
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
                for sc in _list_proto_schedules():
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
                    c2 = sqlite3.connect(_get_db_path(), timeout=10)
                    try:
                        c2.execute("UPDATE proto_schedules SET last_applied = ? WHERE id = ?", (want_side, int(sc["id"])))
                        c2.commit()
                    finally:
                        c2.close()
            except Exception:
                pass
        except asyncio.CancelledError:
            break
        except Exception:
            pass


@asynccontextmanager
async def lifespan(_app: FastAPI):
    try:
        _init_extra_tables()
        _dedupe_paired_tunnels()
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


class NodeMetaReq(BaseModel):
    provider: str = ""
    cost: str = ""
    renewal_date: str = ""
    notes: str = ""
    bw_quota_gb: float = 0.0


class FailoverPairReq(BaseModel):
    name: str = ""
    primary_tid: int
    backup_tid: int
    loss_thresh: int = 30
    hold_sec: int = 60
    failback_sec: int = 300


class ProtoScheduleReq(BaseModel):
    tunnel_id: int
    peak_proto: str
    offpeak_proto: str
    start_hour: int = 20
    end_hour: int = 0


class MigrateNodeReq(BaseModel):
    new_node_id: str
    clone_ports: bool = True



class RestoreDbReq(BaseModel):
    b64_data: str


class RegisterNodeReq(BaseModel):
    join_token: str
    name: str = ""
    hostname: str = ""
    role: str = "kharej"
    public_ip: str = ""


class SshAddReq(BaseModel):
    name: str = ""
    role: str = "iran"
    host: str
    port: int = 22
    username: str = "root"
    password: Optional[str] = None
    private_key: Optional[str] = None
    key_passphrase: Optional[str] = None
    panel_url: Optional[str] = None


class RenameNodeReq(BaseModel):
    name: str
    role: Optional[str] = None


class NodeActionReq(BaseModel):
    action: str
    value: str = ""


class TrafficLimitReq(BaseModel):
    peer_number: str = "1"
    op: str = "get"
    period: str = "monthly"
    direction: str = "both"
    limit_gib: str = ""


class NodeTunnelActionReq(BaseModel):
    peer_number: str
    action: str


class NodeTunnelSwitchReq(BaseModel):
    peer_number: str
    mode: str


class CreateTunnelReq(BaseModel):
    kharej_node_id: str
    iran_node_id: str
    protocol: str = "gre"
    profile: str = "normal"
    enable_ipsec: bool = False
    name: str = ""
    udp_port: str = ""
    vni: str = ""


class TunnelActionReq(BaseModel):
    action: str


class SwitchModeReq(BaseModel):
    mode: str


class RenameTunnelReq(BaseModel):
    name: str


class UploadScriptReq(BaseModel):
    content: str


class PortRuleReq(BaseModel):
    peer_number: str = "1"
    proto: str = "both"
    listen_ip: str
    ports: str
    peer_port: str = ""


class ExecShellReq(BaseModel):
    command: str
    timeout: int = 25


class ChangePasswordReq(BaseModel):
    username: str = "root"
    password: str


class PortProfileReq(BaseModel):
    name: str
    proto: str = "both"
    ports: str
    peer_port: str = ""


class BenchProtocolsReq(BaseModel):
    protocols: Optional[List[str]] = None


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


@app.get("/", response_class=HTMLResponse)
async def index():
    if STATIC_INDEX.is_file():
        return HTMLResponse(STATIC_INDEX.read_text(encoding="utf-8"))
    return HTMLResponse("<h1>GRE Panel UI missing</h1>", status_code=500)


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
            cnt, locked = _record_login_fail(client_ip)
            db.add_log("web", "login_2fa_failed", f"IP {client_ip} invalid 2FA code", False)
            raise HTTPException(401, "Invalid 2FA verification code")

    _clear_login_fails(client_ip)
    response.set_cookie(
        key=SESSION_COOKIE,
        value=_sign_session(u),
        httponly=True,
        samesite="lax",
        max_age=SESSION_TTL,
    )
    return {"ok": True, "username": u}


@app.post("/api/auth/logout-all")
async def logout_all(response: Response, _user: str = Depends(require_auth)):
    db.set_setting("session_secret", secrets.token_hex(32))
    response.delete_cookie(SESSION_COOKIE)
    db.add_log("web", "logout_all", "Rotated session secret — signed out all devices", True)
    return {"ok": True}


@app.post("/api/auth/totp/setup")
async def totp_setup(_user: str = Depends(require_auth)):
    secret = db.get_setting("totp_pending_secret", "") or _totp_gen_secret()
    db.set_setting("totp_pending_secret", secret)
    u = db.get_setting("admin_user", "ata")
    uri = f"otpauth://totp/GRE-Panel:{u}?secret={secret}&issuer=GRE-Panel"
    return {"ok": True, "secret": secret, "uri": uri}


@app.post("/api/auth/totp/enable")
async def totp_enable(req: TotpVerifyReq, _user: str = Depends(require_auth)):
    secret = db.get_setting("totp_pending_secret", "")
    if not secret:
        raise HTTPException(400, "Start 2FA setup first.")
    if not _totp_verify(secret, req.code):
        raise HTTPException(400, "Invalid 6-digit code. Check your authenticator app.")
    db.set_setting("totp_secret", secret)
    db.set_setting("totp_enabled", "1")
    db.set_setting("totp_pending_secret", "")
    db.add_log("web", "totp_enable", "Enabled TOTP 2FA", True)
    return {"ok": True}


@app.post("/api/auth/totp/disable")
async def totp_disable(_user: str = Depends(require_auth)):
    db.set_setting("totp_enabled", "0")
    db.set_setting("totp_secret", "")
    db.set_setting("totp_pending_secret", "")
    db.add_log("web", "totp_disable", "Disabled TOTP 2FA", True)
    return {"ok": True}


@app.post("/api/auth/logout")
async def logout(response: Response):
    response.delete_cookie(SESSION_COOKIE)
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
                        _update_node_bw_usage(node_id, rx_t, tx_t)
                except Exception:
                    pass
                try:
                    if manager._creating_tunnels == 0: db.auto_pair_discovered_tunnels()
                except Exception:
                    pass
                schedule_ui_broadcast()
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
        await ws.send_json({"type": "overview", "data": _build_overview_payload()})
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


@app.get("/api/overview")
async def api_overview(request: Request, _user: str = Depends(require_auth)):
    try:
        if manager._creating_tunnels == 0: db.auto_pair_discovered_tunnels()
    except Exception:
        pass
    return _build_overview_payload(str(request.base_url))


@app.post("/api/nodes/ssh-add")
async def api_ssh_add(req: SshAddReq, request: Request, _user: str = Depends(require_auth)):
    p_url = (req.panel_url or db.get_setting("panel_url") or str(request.base_url)).rstrip("/")
    ok, out = await manager.ssh_add_node(
        host=req.host,
        port=req.port,
        username=req.username,
        password=req.password,
        private_key=req.private_key,
        key_passphrase=req.key_passphrase,
        role=req.role,
        name=req.name,
        panel_url=p_url,
        source="web",
    )
    return {"ok": ok, "output": out}


@app.post("/api/nodes/{node_id}/rename")
async def api_rename_node(node_id: str, req: RenameNodeReq, _user: str = Depends(require_auth)):
    ok, msg = await manager.rename_node(node_id, req.name, role=req.role, source="web")
    if not ok:
        raise HTTPException(400, msg)
    return {"ok": True, "message": msg}


@app.post("/api/nodes/{node_id}/toggle-role")
async def api_toggle_role(node_id: str, _user: str = Depends(require_auth)):
    ok, msg = await manager.toggle_node_role(node_id, source="web")
    if not ok:
        raise HTTPException(404, msg)
    return {"ok": True, "message": msg}


@app.post("/api/nodes/{node_id}/action")
async def api_node_action(node_id: str, req: NodeActionReq, _user: str = Depends(require_auth)):
    ok, out = await manager.run_node_action(node_id, req.action, source="web", value=req.value)
    return {"ok": ok, "output": out}


@app.post("/api/nodes/{node_id}/traffic-limit")
async def api_node_traffic_limit(node_id: str, req: TrafficLimitReq, _user: str = Depends(require_auth)):
    ok, out, _ = await manager.send_rpc(
        node_id,
        "traffic_limit",
        {
            "peer_number": str(req.peer_number),
            "op": req.op,
            "period": req.period,
            "direction": req.direction,
            "limit_gib": req.limit_gib,
        },
        timeout=25.0,
    )
    if req.op != "get":
        db.add_log("web", f"traffic_limit:{req.op}", f"{node_id} #{req.peer_number}: {out[:120]}", ok)
    return {"ok": ok, "output": out}


@app.post("/api/nodes/{node_id}/tunnels/action")
async def api_node_tunnel_action(node_id: str, req: NodeTunnelActionReq, _user: str = Depends(require_auth)):
    ok, out = await manager.run_node_tunnel_action(node_id, req.peer_number, req.action, source="web")
    return {"ok": ok, "output": out}


@app.post("/api/nodes/{node_id}/tunnels/switch-mode")
async def api_node_tunnel_switch(node_id: str, req: NodeTunnelSwitchReq, _user: str = Depends(require_auth)):
    ok, out = await manager.switch_node_tunnel_mode(node_id, req.peer_number, req.mode, source="web")
    return {"ok": ok, "output": out}


@app.delete("/api/nodes/{node_id}")
async def api_delete_node(node_id: str, _user: str = Depends(require_auth)):
    ok, msg = await manager.delete_node(node_id, source="web")
    if not ok:
        raise HTTPException(404, msg)
    return {"ok": True}


@app.get("/api/nodes/{node_id}/ports/{peer_number}")
async def api_node_ports(node_id: str, peer_number: str, _user: str = Depends(require_auth)):
    ok, out = await manager.port_list(node_id, peer_number)
    return {"ok": ok, "output": out}


@app.post("/api/nodes/{node_id}/ports/add")
async def api_node_port_add(node_id: str, req: PortRuleReq, _user: str = Depends(require_auth)):
    ok, out = await manager.port_rule(
        node_id, "port-add", req.peer_number, req.proto, req.listen_ip, req.ports, req.peer_port, source="web"
    )
    return {"ok": ok, "output": out}


@app.post("/api/nodes/{node_id}/ports/remove")
async def api_node_port_remove(node_id: str, req: PortRuleReq, _user: str = Depends(require_auth)):
    ok, out = await manager.port_rule(
        node_id, "port-remove", req.peer_number, req.proto, req.listen_ip, req.ports, "", source="web"
    )
    return {"ok": ok, "output": out}


@app.post("/api/tunnels/create")
async def api_create_tunnel(req: CreateTunnelReq, _user: str = Depends(require_auth)):
    ok, msg, tunnel = await manager.create_paired_tunnel(
        kharej_node_id=req.kharej_node_id,
        iran_node_id=req.iran_node_id,
        protocol=req.protocol,
        profile=req.profile,
        enable_ipsec=req.enable_ipsec,
        name=req.name,
        udp_port=req.udp_port,
        vni=req.vni,
        source="web",
    )
    return {"ok": ok, "output": msg, "tunnel": tunnel}


@app.post("/api/tunnels/{tid}/action")
async def api_tunnel_action(tid: int, req: TunnelActionReq, _user: str = Depends(require_auth)):
    ok, out = await manager.run_paired_tunnel_action(tid, req.action, source="web")
    return {"ok": ok, "output": out}


@app.post("/api/tunnels/{tid}/switch-mode")
async def api_tunnel_switch(tid: int, req: SwitchModeReq, _user: str = Depends(require_auth)):
    ok, out = await manager.switch_paired_tunnel_mode(tid, req.mode, source="web")
    return {"ok": ok, "output": out}


@app.delete("/api/tunnels/{tid}")
async def api_tunnel_delete(tid: int, _user: str = Depends(require_auth)):
    ok, out = await manager.delete_paired_tunnel(tid, source="web")
    return {"ok": ok, "output": out}


@app.post("/api/tunnels/{tid}/rename")
async def api_tunnel_rename(tid: int, req: RenameTunnelReq, _user: str = Depends(require_auth)):
    clean = (req.name or "").strip()
    if not clean or len(clean) > 48:
        raise HTTPException(400, "Tunnel name must be 1-48 characters.")
    if not _rename_paired_tunnel(tid, clean):
        raise HTTPException(404, "Paired tunnel not found.")
    db.add_log("web", "rename_tunnel", f"#{tid} -> {clean}", True)
    return {"ok": True, "name": clean}


@app.post("/api/tunnels/sync-names")
async def api_tunnels_sync_names(_user: str = Depends(require_auth)):
    changed = _sync_paired_tunnel_names(None)
    db.add_log("web", "sync_tunnel_names", f"Synced {changed} paired tunnel(s)", True)
    return {"ok": True, "updated": changed}


@app.get("/api/backup/db")
async def api_backup_db(_user: str = Depends(require_auth)):
    db_path = _get_db_path()
    if not os.path.isfile(db_path):
        raise HTTPException(404, f"Database file not found at {db_path}")
    with tempfile.NamedTemporaryFile(prefix="gre-panel-backup-", suffix=".db", delete=False) as tf:
        tmp_path = tf.name
    try:
        src = sqlite3.connect(db_path, timeout=10)
        dst = sqlite3.connect(tmp_path)
        try:
            src.backup(dst)
        finally:
            dst.close()
            src.close()
        data = Path(tmp_path).read_bytes()
    finally:
        try:
            os.remove(tmp_path)
        except OSError:
            pass
    ts = time.strftime("%Y%m%d-%H%M%S")
    return Response(
        content=data,
        media_type="application/octet-stream",
        headers={"Content-Disposition": f'attachment; filename="gre-panel-{ts}.db"'},
    )


@app.get("/api/backup/json")
async def api_backup_json(_user: str = Depends(require_auth)):
    nodes = db.list_nodes()
    for n in nodes:
        n.pop("node_token", None)
    payload = {
        "exported_at": int(time.time()),
        "panel_url": db.get_setting("panel_url"),
        "nodes": nodes,
        "paired_tunnels": db.list_paired_tunnels(),
    }
    ts = time.strftime("%Y%m%d-%H%M%S")
    return Response(
        content=json.dumps(payload, indent=2),
        media_type="application/json",
        headers={"Content-Disposition": f'attachment; filename="gre-panel-topology-{ts}.json"'},
    )


def _file_meta(p: Path) -> Dict[str, Any]:
    if not p.is_file():
        return {"exists": False, "size": 0, "mtime": 0, "sha256": ""}
    data = p.read_bytes()
    st = p.stat()
    return {
        "exists": True,
        "size": st.st_size,
        "mtime": int(st.st_mtime),
        "sha256": hashlib.sha256(data).hexdigest()[:12],
    }


@app.get("/api/script/info")
async def api_script_info(_user: str = Depends(require_auth)):
    return {
        "ok": True,
        "gre_tunnel": _file_meta(GRE_TUNNEL_SH),
        "gre_agent": _file_meta(AGENT_PY),
    }


@app.post("/api/script/upload")
async def api_script_upload(req: UploadScriptReq, _user: str = Depends(require_auth)):
    content = (req.content or "").replace("\r\n", "\n")
    if len(content) < 500 or "#!/usr/bin/env bash" not in content[:200] or "owner=gre-tunnel.sh" not in content[:2000]:
        raise HTTPException(400, "Invalid gre-tunnel.sh file (missing expected script header/markers).")
    if len(content.encode("utf-8")) > 2 * 1024 * 1024:
        raise HTTPException(400, "Script file is too large (max 2 MB).")

    with tempfile.NamedTemporaryFile("w", encoding="utf-8", prefix="gre-upload-", suffix=".sh", delete=False) as tf:
        tf.write(content)
        tmp_path = tf.name
    try:
        res = subprocess.run(["bash", "-n", tmp_path], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
        if res.returncode != 0:
            err = (res.stderr or res.stdout or "bash -n failed").strip()
            raise HTTPException(400, f"Bash syntax error: {err[:300]}")
        GRE_TUNNEL_SH.parent.mkdir(parents=True, exist_ok=True)
        if GRE_TUNNEL_SH.is_file():
            backup_p = GRE_TUNNEL_SH.with_name(GRE_TUNNEL_SH.name + ".previous")
            try:
                backup_p.write_bytes(GRE_TUNNEL_SH.read_bytes())
            except Exception:
                pass
        os.chmod(tmp_path, 0o755)
        os.replace(tmp_path, GRE_TUNNEL_SH)
    except HTTPException:
        try:
            os.remove(tmp_path)
        except OSError:
            pass
        raise
    except Exception as e:
        try:
            os.remove(tmp_path)
        except OSError:
            pass
        raise HTTPException(500, f"Could not save script: {e}")

    meta = _file_meta(GRE_TUNNEL_SH)
    db.add_log("web", "upload_script", f"Updated panel gre-tunnel.sh ({meta['size']} B, {meta['sha256']})", True)
    return {"ok": True, "gre_tunnel": meta}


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
        res = await asyncio.get_running_loop().run_in_executor(None, _send)
        if not res.get("ok"):
            raise HTTPException(502, res.get("description") or "Telegram API rejected the message.")
        db.add_log("web", "test_telegram", f"Sent test message to {chat_id}", True)
        return {"ok": True, "message": "Test message sent to Telegram."}
    except HTTPException:
        raise
    except Exception as exc:
        db.add_log("web", "test_telegram", str(exc)[:180], False)
        raise HTTPException(502, f"Telegram send failed: {exc}")


@app.get("/api/history/node/{node_id}")
async def api_node_history(node_id: str, hours: float = 6.0, _user: str = Depends(require_auth)):
    _init_extra_tables()
    since = int(time.time() - max(0.25, min(24.0, hours)) * 3600)
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        rows = conn.execute(
            "SELECT ts, cpu, ram, rx, tx FROM node_history WHERE node_id = ? AND ts >= ? ORDER BY ts ASC",
            (node_id, since),
        ).fetchall()
        pts = [dict(r) for r in rows]
        if len(pts) > 120:
            step = max(1, len(pts) // 120)
            pts = pts[::step]
        return {"ok": True, "points": pts}
    finally:
        conn.close()


@app.get("/api/history/tunnel/{tid}")
async def api_tunnel_history(tid: int, hours: float = 6.0, _user: str = Depends(require_auth)):
    _init_extra_tables()
    since = int(time.time() - max(0.25, min(24.0, hours)) * 3600)
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        rows = conn.execute(
            "SELECT ts, ping_ms, loss_pct, rx, tx FROM tunnel_history WHERE tunnel_id = ? AND ts >= ? ORDER BY ts ASC",
            (tid, since),
        ).fetchall()
        pts = [dict(r) for r in rows]
        if len(pts) > 120:
            step = max(1, len(pts) // 120)
            pts = pts[::step]
        return {"ok": True, "points": pts}
    finally:
        conn.close()


@app.get("/api/speedtests/{tid}")
async def api_speedtest_history(tid: int, limit: int = 10, _user: str = Depends(require_auth)):
    _init_extra_tables()
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        rows = conn.execute(
            "SELECT id, ts, dl_mbps, ul_mbps, ping_ms, jitter_ms, loss_pct, protocol FROM speedtest_history WHERE tunnel_id = ? ORDER BY ts DESC LIMIT ?",
            (tid, max(1, min(30, limit))),
        ).fetchall()
        return {"ok": True, "items": [dict(r) for r in rows]}
    finally:
        conn.close()


@app.post("/api/tunnels/{tid}/benchmark-protocols")
async def api_benchmark_protocols(tid: int, req: BenchProtocolsReq, _user: str = Depends(require_auth)):
    ok, data = await manager.benchmark_paired_tunnel_protocols(tid, protocols=req.protocols, source="web")
    if not ok:
        raise HTTPException(400, data.get("error", "Benchmark failed"))
    return {"ok": True, **data}


@app.get("/api/port-profiles")
async def api_list_port_profiles(_user: str = Depends(require_auth)):
    _init_extra_tables()
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        rows = conn.execute("SELECT id, name, proto, ports, peer_port FROM port_profiles ORDER BY id ASC").fetchall()
        return {"ok": True, "profiles": [dict(r) for r in rows]}
    finally:
        conn.close()


@app.post("/api/port-profiles")
async def api_save_port_profile(req: PortProfileReq, _user: str = Depends(require_auth)):
    _init_extra_tables()
    name = (req.name or "").strip()[:48]
    ports = (req.ports or "").strip()[:120]
    proto = req.proto if req.proto in ("both", "tcp", "udp") else "both"
    if not name or not ports:
        raise HTTPException(400, "Profile name and ports are required.")
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute(
            "INSERT OR REPLACE INTO port_profiles(name, proto, ports, peer_port) VALUES(?, ?, ?, ?)",
            (name, proto, ports, (req.peer_port or "").strip()[:16]),
        )
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@app.delete("/api/port-profiles/{pid}")
async def api_delete_port_profile(pid: int, _user: str = Depends(require_auth)):
    _init_extra_tables()
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute("DELETE FROM port_profiles WHERE id = ?", (pid,))
        conn.commit()
        return {"ok": True}
    finally:
        conn.close()


@app.post("/api/nodes/{node_id}/exec")
async def api_node_exec(node_id: str, req: ExecShellReq, _user: str = Depends(require_auth)):
    cmd = (req.command or "").strip()
    if not cmd:
        raise HTTPException(400, "Command is required.")
    ok, out, _ = await manager.send_rpc(node_id, "exec_shell", {"command": cmd, "timeout": min(30, max(3, req.timeout))}, timeout=35.0)
    n = db.get_node(node_id) or {"name": node_id}
    db.add_log("web", "node:exec", f"{n['name']}: {cmd[:90]}", ok)
    return {"ok": ok, "output": out}


@app.post("/api/nodes/{node_id}/meta")
async def api_node_meta(node_id: str, req: NodeMetaReq, _user: str = Depends(require_auth)):
    n = db.get_node(node_id)
    if not n:
        raise HTTPException(404, "Server not found.")
    _set_node_meta(node_id, req.provider.strip(), req.cost.strip(), req.renewal_date.strip(), req.notes.strip(), req.bw_quota_gb)
    db.add_log("web", "node_meta", f"Updated metadata for {n['name']}", True)
    schedule_ui_broadcast()
    return {"ok": True}


@app.post("/api/backup/restore")
async def api_backup_restore(req: RestoreDbReq, _user: str = Depends(require_auth)):
    try:
        raw = base64.b64decode(req.b64_data, validate=True)
    except Exception:
        raise HTTPException(400, "Invalid base64 database payload.")
    if len(raw) < 4096 or len(raw) > 50 * 1024 * 1024 or not raw.startswith(b"SQLite format 3\x00"):
        raise HTTPException(400, "Uploaded file is not a valid SQLite 3 database.")

    with tempfile.NamedTemporaryFile(prefix="gre-restore-", suffix=".db", delete=False) as tf:
        tf.write(raw)
        tmp_path = tf.name
    try:
        chk = sqlite3.connect(tmp_path, timeout=10)
        try:
            integ = chk.execute("PRAGMA integrity_check").fetchone()
            if not integ or str(integ[0]).lower() != "ok":
                raise HTTPException(400, "SQLite integrity check failed.")
            tbls = {r[0] for r in chk.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
            if not {"nodes", "settings", "paired_tunnels"}.issubset(tbls):
                raise HTTPException(400, "Database is missing required GRE Panel tables.")
        finally:
            chk.close()

        db_path = _get_db_path()
        if os.path.isfile(db_path):
            bak_path = f"{db_path}.pre-restore.{int(time.time())}.bak"
            try:
                Path(bak_path).write_bytes(Path(db_path).read_bytes())
            except Exception:
                pass
        os.replace(tmp_path, db_path)
        _init_extra_tables()
        _dedupe_paired_tunnels()
        db.add_log("web", "backup_restore", "Restored panel.db from uploaded backup", True)
        schedule_ui_broadcast()
        return {"ok": True, "message": "Database restored cleanly. Previous copy backed up on server."}
    except HTTPException:
        try:
            os.remove(tmp_path)
        except OSError:
            pass
        raise
    except Exception as e:
        try:
            os.remove(tmp_path)
        except OSError:
            pass
        raise HTTPException(500, f"Restore failed: {e}")


@app.post("/api/nodes/{node_id}/change-password")
async def api_node_change_password(node_id: str, req: ChangePasswordReq, _user: str = Depends(require_auth)):
    username = (req.username or "root").strip()
    pw = req.password or ""
    if not re.match(r"^[a-z_][a-z0-9_-]{0,31}$", username):
        raise HTTPException(400, "Invalid Linux username.")
    if len(pw) < 6 or len(pw) > 128 or "\n" in pw or "\r" in pw:
        raise HTTPException(400, "Password must be 6-128 characters with no line breaks.")
    ok, out, _ = await manager.send_rpc(
        node_id,
        "change_password",
        {"username": username, "password": pw},
        timeout=20.0,
    )
    n = db.get_node(node_id) or {"name": node_id}
    db.add_log("web", "node:change_password", f"{n['name']}: updated password for {username}", ok)
    return {"ok": ok, "output": out}


@app.get("/api/logs/export")
async def api_export_logs(format: str = "csv", limit: int = 200, _user: str = Depends(require_auth)):
    rows = db.list_logs(max(10, min(500, limit)))
    ts = time.strftime("%Y%m%d-%H%M%S")
    if format.lower() == "json":
        return Response(
            content=json.dumps(rows, indent=2),
            media_type="application/json",
            headers={"Content-Disposition": f'attachment; filename="gre-activity-{ts}.json"'},
        )
    buf = io.StringIO()
    w = csv.writer(buf)
    w.writerow(["timestamp", "time_utc", "source", "action", "detail", "status"])
    for r in rows:
        t_str = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(r.get("ts", 0)))
        w.writerow([r.get("ts", 0), t_str, r.get("source", ""), r.get("action", ""), r.get("detail", ""), "OK" if r.get("ok") else "Failed"])
    return Response(
        content=buf.getvalue(),
        media_type="text/csv",
        headers={"Content-Disposition": f'attachment; filename="gre-activity-{ts}.csv"'},
    )


# ==============================================================================
# LIVE STREAMING WEB CONSOLE, FIREWALL AUDIT, PORT STATS, FAILOVER PAIRS,
# PROTOCOL SCHEDULES & NODE MIGRATION
# ==============================================================================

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


@app.get("/api/nodes/{node_id}/port-stats")
async def api_node_port_stats(node_id: str, _user: str = Depends(require_auth)):
    ok, out, data = await manager.send_rpc(node_id, "port_stats", {}, timeout=12.0)
    return {"ok": ok, "output": out, "stats": (data or {}).get("stats", {})}


@app.post("/api/nodes/{node_id}/firewall-audit")
async def api_node_firewall_audit(node_id: str, _user: str = Depends(require_auth)):
    ok, out, data = await manager.send_rpc(node_id, "firewall_audit", {}, timeout=20.0)
    n = db.get_node(node_id) or {"name": node_id}
    db.add_log("web", "firewall_audit", f"{n['name']}: {(data or {}).get('public_count', 0)} public ports", ok)
    return {"ok": ok, "output": out, "data": data or {}}


@app.post("/api/nodes/{old_node_id}/migrate")
async def api_migrate_node(old_node_id: str, req: MigrateNodeReq, _user: str = Depends(require_auth)):
    old_n = db.get_node(old_node_id)
    new_n = db.get_node(req.new_node_id)
    if not old_n or not new_n:
        raise HTTPException(404, "Source or replacement server not found.")
    if old_node_id == req.new_node_id:
        raise HTTPException(400, "Replacement server must be different from source server.")
    if not manager.is_connected(req.new_node_id):
        raise HTTPException(400, f"Replacement server '{new_n['name']}' is offline.")

    tunnels = db.list_paired_tunnels()
    affected = [t for t in tunnels if t["kharej_node_id"] == old_node_id or t["iran_node_id"] == old_node_id]
    if not affected:
        return {"ok": True, "migrated": 0, "steps": [], "output": "No paired tunnels found on source server."}

    steps = []
    ok_count = 0
    for t in affected:
        is_kh = t["kharej_node_id"] == old_node_id
        kh_id = req.new_node_id if is_kh else t["kharej_node_id"]
        ir_id = req.new_node_id if not is_kh else t["iran_node_id"]
        new_name = (t.get("name") or "").replace(old_n["name"], new_n["name"]) or f"{new_n['name']}"

        # Capture existing Iran-side port rules before migrating if possible
        saved_rules: List[Dict[str, str]] = []
        if req.clone_ports and manager.is_connected(t["iran_node_id"]):
            ok_p, raw_p = await manager.port_list(t["iran_node_id"], str(t.get("iran_peer_number") or t["peer_number"]))
            if ok_p:
                saved_rules = _parse_port_rules_py(raw_p)

        ok_c, msg_c, new_rec = await manager.create_paired_tunnel(
            kharej_node_id=kh_id,
            iran_node_id=ir_id,
            protocol=t.get("protocol", "gre"),
            profile=t.get("profile", "normal"),
            enable_ipsec=bool(t.get("ipsec_psk")),
            name=new_name,
            source="migrate",
        )
        cloned_cnt = 0
        if ok_c and new_rec and saved_rules:
            dst_ir_ip = new_rec["iran_ip"]
            dst_ir_pn = str(new_rec["peer_number"])
            for r in saved_rules:
                ok_a, _ = await manager.port_rule(ir_id, "port-add", dst_ir_pn, r["proto"], dst_ir_ip, r["ports"], "", source="migrate")
                if ok_a:
                    cloned_cnt += 1
        if ok_c:
            ok_count += 1
        steps.append({
            "old_tid": t["id"],
            "old_label": f"#{t['peer_number']} {t.get('name') or ''}".strip(),
            "ok": ok_c,
            "new_peer": new_rec["peer_number"] if new_rec else None,
            "cloned_ports": cloned_cnt,
            "detail": (msg_c or "").splitlines()[0][:120],
        })

    db.add_log("web", "migrate_node", f"{old_n['name']} -> {new_n['name']}: {ok_count}/{len(affected)} tunnels", ok_count > 0)
    schedule_ui_broadcast()
    return {"ok": ok_count == len(affected), "migrated": ok_count, "total": len(affected), "steps": steps}


@app.get("/api/failover-pairs")
async def api_list_failover(_user: str = Depends(require_auth)):
    return {"ok": True, "pairs": _list_failover_pairs()}


@app.post("/api/failover-pairs")
async def api_create_failover(req: FailoverPairReq, _user: str = Depends(require_auth)):
    if req.primary_tid == req.backup_tid:
        raise HTTPException(400, "Primary and backup tunnels must be different.")
    if not db.get_paired_tunnel(req.primary_tid) or not db.get_paired_tunnel(req.backup_tid):
        raise HTTPException(404, "Primary or backup tunnel not found.")
    _init_extra_tables()
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute(
            "INSERT INTO failover_pairs(name, primary_tid, backup_tid, loss_thresh, hold_sec, failback_sec) VALUES(?,?,?,?,?,?)",
            (
                req.name.strip()[:48] or f"T#{req.primary_tid}->T#{req.backup_tid}",
                req.primary_tid,
                req.backup_tid,
                max(5, min(100, req.loss_thresh)),
                max(15, min(600, req.hold_sec)),
                max(30, min(3600, req.failback_sec)),
            ),
        )
        conn.commit()
    finally:
        conn.close()
    schedule_ui_broadcast()
    return {"ok": True}


@app.delete("/api/failover-pairs/{fid}")
async def api_delete_failover(fid: int, _user: str = Depends(require_auth)):
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute("DELETE FROM failover_pairs WHERE id = ?", (fid,))
        conn.commit()
    finally:
        conn.close()
    schedule_ui_broadcast()
    return {"ok": True}


@app.post("/api/failover-pairs/{fid}/swing")
async def api_swing_failover(fid: int, _user: str = Depends(require_auth)):
    pairs = _list_failover_pairs()
    cur = next((p for p in pairs if int(p["id"]) == fid), None)
    if not cur:
        raise HTTPException(404, "Failover pair not found.")
    target = "backup" if cur["active_side"] == "primary" else "primary"
    ok, msg = await _swing_failover_pair(fid, target, source="web")
    return {"ok": ok, "output": msg, "active_side": target}


@app.get("/api/schedules")
async def api_list_schedules(_user: str = Depends(require_auth)):
    return {"ok": True, "schedules": _list_proto_schedules()}


@app.post("/api/schedules")
async def api_create_schedule(req: ProtoScheduleReq, _user: str = Depends(require_auth)):
    if req.peak_proto not in VALID_MODES or req.offpeak_proto not in VALID_MODES:
        raise HTTPException(400, "Invalid protocol selected.")
    if not db.get_paired_tunnel(req.tunnel_id):
        raise HTTPException(404, "Tunnel not found.")
    _init_extra_tables()
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute(
            "INSERT INTO proto_schedules(tunnel_id, peak_proto, offpeak_proto, start_hour, end_hour) VALUES(?,?,?,?,?)",
            (req.tunnel_id, req.peak_proto, req.offpeak_proto, max(0, min(23, req.start_hour)), max(0, min(23, req.end_hour))),
        )
        conn.commit()
    finally:
        conn.close()
    schedule_ui_broadcast()
    return {"ok": True}


@app.delete("/api/schedules/{sid}")
async def api_delete_schedule(sid: int, _user: str = Depends(require_auth)):
    conn = sqlite3.connect(_get_db_path(), timeout=10)
    try:
        conn.execute("DELETE FROM proto_schedules WHERE id = ?", (sid,))
        conn.commit()
    finally:
        conn.close()
    schedule_ui_broadcast()
    return {"ok": True}
