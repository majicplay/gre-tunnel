#!/usr/bin/env bash
set -euo pipefail

(( EUID == 0 )) || { echo "Run with sudo." >&2; exit 1; }

PANEL_URL=""
JOIN_TOKEN=""
ROLE="kharej"
NODE_NAME=""
LOCAL_SCRIPT=""

while (( $# > 0 )); do
    case "$1" in
        --panel) PANEL_URL="${2:-}"; shift 2 ;;
        --token) JOIN_TOKEN="${2:-}"; shift 2 ;;
        --role)  ROLE="${2:-kharej}"; shift 2 ;;
        --name)  NODE_NAME="${2:-}"; shift 2 ;;
        --local-script) LOCAL_SCRIPT="${2:-}"; shift 2 ;;
        *) shift ;;
    esac
done

[[ -n $PANEL_URL && -n $JOIN_TOKEN ]] || {
    echo "Usage: sudo bash install-node.sh --panel https://panel.example.com --token JOIN_TOKEN --role iran|kharej [--name MyServer] [--local-script /path/to/gre-tunnel.sh]" >&2
    exit 1
}

PANEL_URL="${PANEL_URL%/}"
AGENT_DIR=/opt/gre-agent
LIB_DIR=/usr/local/lib/gre-panel
CONF_FILE=/etc/gre-panel/agent.json

command -v python3 >/dev/null 2>&1 || { echo "Error: python3 is required." >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "Error: curl is required." >&2; exit 1; }

install -d -m 0755 "$AGENT_DIR" "$LIB_DIR" /etc/gre-panel

echo "Downloading gre-agent.py from $PANEL_URL..."
curl -4 --compressed -fsSL --retry 2 --retry-delay 2 --connect-timeout 10 --max-time 45 "$PANEL_URL/dl/gre-agent.py" -o "$AGENT_DIR/gre-agent.py.tmp"
chmod 0755 "$AGENT_DIR/gre-agent.py.tmp"
mv -fT "$AGENT_DIR/gre-agent.py.tmp" "$AGENT_DIR/gre-agent.py"

if [[ -n "$LOCAL_SCRIPT" && -f "$LOCAL_SCRIPT" && -s "$LOCAL_SCRIPT" ]]; then
    echo "Using local gre-tunnel.sh ($LOCAL_SCRIPT)..."
    if [[ "$(realpath -e "$LOCAL_SCRIPT" 2>/dev/null || echo "$LOCAL_SCRIPT")" != "$(realpath -e "$LIB_DIR/gre-tunnel.sh" 2>/dev/null || echo "$LIB_DIR/gre-tunnel.sh")" ]]; then
        install -m 0755 "$LOCAL_SCRIPT" "$LIB_DIR/gre-tunnel.sh.tmp"
        mv -fT "$LIB_DIR/gre-tunnel.sh.tmp" "$LIB_DIR/gre-tunnel.sh"
    fi
else
    echo "Downloading gre-tunnel.sh from $PANEL_URL..."
    if curl -4 --compressed -fsSL --retry 1 --retry-delay 2 --connect-timeout 10 --max-time 45 "$PANEL_URL/dl/gre-tunnel.sh" -o "$LIB_DIR/gre-tunnel.sh.tmp" 2>/dev/null && [[ -s "$LIB_DIR/gre-tunnel.sh.tmp" ]]; then
        chmod 0755 "$LIB_DIR/gre-tunnel.sh.tmp"
        mv -fT "$LIB_DIR/gre-tunnel.sh.tmp" "$LIB_DIR/gre-tunnel.sh"
    else
        rm -f "$LIB_DIR/gre-tunnel.sh.tmp"
        local_src=""
        for cand in /root/gre-tunnel.sh /usr/local/lib/gre-tunnel/gre-tunnel.sh /usr/local/lib/gre-panel/gre-tunnel.sh; do
            if [[ -f "$cand" && -s "$cand" ]]; then
                local_src="$cand"
                break
            fi
        done
        if [[ -n "$local_src" ]]; then
            echo "Panel download timed out; using local $local_src"
            if [[ "$local_src" != "$LIB_DIR/gre-tunnel.sh" ]]; then
                install -m 0755 "$local_src" "$LIB_DIR/gre-tunnel.sh"
            fi
        else
            echo "Error: Could not download gre-tunnel.sh and no local copy found." >&2
            exit 1
        fi
    fi
fi

python3 - "$CONF_FILE" "$PANEL_URL" "$JOIN_TOKEN" "$ROLE" "$NODE_NAME" <<'PY'
import json, os, sys
path, url, tok, role, name = sys.argv[1:6]
cfg = {}
if os.path.isfile(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            cfg = json.load(f)
    except Exception:
        cfg = {}
cfg["panel_url"] = url
cfg["role"] = "iran" if role.lower() in ("iran", "b") else "kharej"
if name:
    cfg["name"] = name
if not cfg.get("node_token"):
    cfg["join_token"] = tok
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY

PY_BIN=$(command -v python3)
cat > /etc/systemd/system/gre-agent.service <<EOF
[Unit]
Description=GRE Panel Node Agent
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
Environment=GRE_AGENT_CONF=$CONF_FILE
Environment=GRE_SCRIPT_PATH=$LIB_DIR/gre-tunnel.sh
ExecStart=$PY_BIN $AGENT_DIR/gre-agent.py
Restart=always
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF

systemctl disable --now gre-tunnel-tgbot.service >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl enable gre-agent.service >/dev/null 2>&1
systemctl restart gre-agent.service

echo "GRE Agent installed and connecting to $PANEL_URL (role: $ROLE)!"
