#!/usr/bin/env bash
# Non-interactive fleet installer for singbox-agent + official sing-box v1.14.9 on Linux (amd64/arm64).
set -euo pipefail

SINGBOX_VERSION="${SINGBOX_VERSION:-1.14.9}"
SINGBOX_SHA256=""
PROTOCOL="vless-reality"
PUBLIC_HOST=""
API_LISTEN="0.0.0.0:8443"
CONFIG_PATH="/etc/singbox-agent/agent.toml"
DATA_DIR="/var/lib/singbox-agent"
SINGBOX_BIN="/usr/local/bin/sing-box"
AGENT_INSTALL_BIN="/usr/local/bin/singbox-agent"
AGENT_URL=""
AGENT_SHA256=""
AGENT_LOCAL_BIN=""
TLS_MODE="acme"
ACME_EMAIL=""
CLUSTER_MODE="standalone"
NODE_ID=""
NODE_NAME=""
REGION=""
TRAFFIC_MULTIPLIER="1.0"
CONTROL_PLANE_URL=""
CONTROL_PLANE_TOKEN=""
ALLOWED_IPS=""
REGISTER_URL=""
REGISTER_TOKEN=""
API_TOKEN=""
JSON_OUTPUT=0
UNINSTALL=0
FORCE=0

usage() {
  cat <<'EOF'
Usage: install.sh [OPTIONS]

Options:
  --public-host <IP|DOMAIN>      Public IPv4/IPv6 or domain (auto-detected if omitted)
  --protocol <anytls|vless-reality|both>  Initial inbound protocol (default: vless-reality)
  --singbox-version <VER>        Official sing-box version (default: 1.14.9)
  --singbox-sha256 <HEX>         Expected SHA256 checksum for sing-box release tarball
  --agent-url <URL>              Download URL for singbox-agent binary or .tar.gz
  --agent-sha256 <HEX>           Expected SHA256 checksum for --agent-url
  --agent-bin <PATH>             Path to local pre-built singbox-agent binary
  --api-listen <ADDR:PORT>       HTTPS API listen address (default: 0.0.0.0:8443)
  --token <TOKEN>                Explicit Bearer token (auto-generated if omitted)
  --tls-mode <acme|self-signed|static>  HTTPS TLS mode (default: acme)
  --acme-email <EMAIL>           Optional ACME contact email
  --cluster-mode <standalone|managed>   Cluster mode (default: standalone)
  --node-id <ID>                 Unique node ID reported to panel
  --node-name <NAME>             Display name for panel
  --region <CODE>                Region code (e.g. JP, SG, US)
  --traffic-multiplier <FLOAT>   Billing traffic multiplier (default: 1.0)
  --control-plane-url <URL>      Push heartbeat URL on your subscription panel
  --control-plane-token <TOKEN>  Push heartbeat Bearer token
  --allowed-ips <CSV>            Comma-separated IP/CIDR allowlist added to agent.toml
  --register-url <URL>           Optional panel auto-registration callback URL
  --register-token <TOKEN>       Optional Bearer token for --register-url
  --force                        Overwrite existing config/state
  --json                         Print machine-readable summary JSON
  --uninstall                    Stop and remove singbox-agent systemd unit
  -h, --help                     Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --public-host) PUBLIC_HOST="$2"; shift 2 ;;
    --protocol) PROTOCOL="$2"; shift 2 ;;
    --singbox-version) SINGBOX_VERSION="$2"; shift 2 ;;
    --singbox-sha256) SINGBOX_SHA256="$2"; shift 2 ;;
    --agent-url) AGENT_URL="$2"; shift 2 ;;
    --agent-sha256) AGENT_SHA256="$2"; shift 2 ;;
    --agent-bin) AGENT_LOCAL_BIN="$2"; shift 2 ;;
    --api-listen) API_LISTEN="$2"; shift 2 ;;
    --token) API_TOKEN="$2"; shift 2 ;;
    --tls-mode) TLS_MODE="$2"; shift 2 ;;
    --acme-email) ACME_EMAIL="$2"; shift 2 ;;
    --cluster-mode) CLUSTER_MODE="$2"; shift 2 ;;
    --node-id) NODE_ID="$2"; shift 2 ;;
    --node-name) NODE_NAME="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    --traffic-multiplier) TRAFFIC_MULTIPLIER="$2"; shift 2 ;;
    --control-plane-url) CONTROL_PLANE_URL="$2"; shift 2 ;;
    --control-plane-token) CONTROL_PLANE_TOKEN="$2"; shift 2 ;;
    --allowed-ips) ALLOWED_IPS="$2"; shift 2 ;;
    --register-url) REGISTER_URL="$2"; shift 2 ;;
    --register-token) REGISTER_TOKEN="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --json) JSON_OUTPUT=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ "$EUID" -ne 0 ]]; then
  echo "ERROR: Please run install.sh as root (sudo)." >&2
  exit 1
fi

if [[ "$UNINSTALL" -eq 1 ]]; then
  if command -v singbox-agent >/dev/null 2>&1; then
    singbox-agent service uninstall || true
  fi
  rm -f "$AGENT_INSTALL_BIN"
  echo "Uninstalled singbox-agent service and binary (data preserved in $DATA_DIR)."
  exit 0
fi

UNAME_ARCH="$(uname -m)"
case "$UNAME_ARCH" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "ERROR: Unsupported architecture: $UNAME_ARCH" >&2; exit 1 ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# 1. Install or verify official sing-box binary
if [[ ! -x "$SINGBOX_BIN" ]]; then
  SB_ARCHIVE="sing-box-${SINGBOX_VERSION}-linux-${ARCH}.tar.gz"
  SB_URL="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/${SB_ARCHIVE}"
  echo "Downloading official sing-box v${SINGBOX_VERSION} (${ARCH})..."
  curl -fsSL --retry 3 -o "${TMP_DIR}/${SB_ARCHIVE}" "$SB_URL"
  if [[ -n "$SINGBOX_SHA256" ]]; then
    ACTUAL_SB_SHA="$(sha256sum "${TMP_DIR}/${SB_ARCHIVE}" | awk '{print $1}')"
    if [[ "${ACTUAL_SB_SHA,,}" != "${SINGBOX_SHA256,,}" ]]; then
      echo "ERROR: sing-box SHA256 mismatch: expected ${SINGBOX_SHA256}, got ${ACTUAL_SB_SHA}" >&2
      exit 1
    fi
  fi
  tar -xzf "${TMP_DIR}/${SB_ARCHIVE}" -C "$TMP_DIR"
  install -m 0755 "${TMP_DIR}/sing-box-${SINGBOX_VERSION}-linux-${ARCH}/sing-box" "$SINGBOX_BIN"
fi

# 2. Install singbox-agent binary
if [[ -n "$AGENT_LOCAL_BIN" ]]; then
  install -m 0755 "$AGENT_LOCAL_BIN" "$AGENT_INSTALL_BIN"
elif [[ -n "$AGENT_URL" ]]; then
  echo "Downloading singbox-agent from ${AGENT_URL}..."
  DEST="${TMP_DIR}/agent-download"
  curl -fsSL --retry 3 -o "$DEST" "$AGENT_URL"
  if [[ -n "$AGENT_SHA256" ]]; then
    ACTUAL_SHA="$(sha256sum "$DEST" | awk '{print $1}')"
    if [[ "${ACTUAL_SHA,,}" != "${AGENT_SHA256,,}" ]]; then
      echo "ERROR: singbox-agent SHA256 mismatch: expected ${AGENT_SHA256}, got ${ACTUAL_SHA}" >&2
      exit 1
    fi
  fi
  if [[ "$AGENT_URL" == *.tar.gz || "$AGENT_URL" == *.tgz ]]; then
    tar -xzf "$DEST" -C "$TMP_DIR"
    FOUND_BIN="$(find "$TMP_DIR" -maxdepth 3 -type f -name singbox-agent | head -n1)"
    if [[ -z "$FOUND_BIN" ]]; then
      echo "ERROR: singbox-agent binary not found inside archive" >&2
      exit 1
    fi
    install -m 0755 "$FOUND_BIN" "$AGENT_INSTALL_BIN"
  else
    install -m 0755 "$DEST" "$AGENT_INSTALL_BIN"
  fi
elif [[ ! -x "$AGENT_INSTALL_BIN" ]]; then
  echo "ERROR: Provide --agent-bin <path> or --agent-url <url>." >&2
  exit 1
fi

# 3. Auto-detect public IP if omitted
if [[ -z "$PUBLIC_HOST" ]]; then
  PUBLIC_HOST="$(curl -fsSL -m 5 https://api.ipify.org || curl -fsSL -m 5 https://ifconfig.me || true)"
  PUBLIC_HOST="$(echo "$PUBLIC_HOST" | tr -d '[:space:]')"
  if [[ -z "$PUBLIC_HOST" ]]; then
    echo "ERROR: Failed to auto-detect public host; pass --public-host <IP|DOMAIN>." >&2
    exit 1
  fi
fi

# 4. Run singbox-agent init
INIT_ARGS=(
  init
  --protocol "$PROTOCOL"
  --public-host "$PUBLIC_HOST"
  --config-path "$CONFIG_PATH"
  --data-dir "$DATA_DIR"
  --singbox-bin "$SINGBOX_BIN"
  --api-listen "$API_LISTEN"
  --tls-mode "$TLS_MODE"
  --cluster-mode "$CLUSTER_MODE"
  --traffic-multiplier "$TRAFFIC_MULTIPLIER"
  --install-systemd
)
[[ -n "$ACME_EMAIL" ]] && INIT_ARGS+=(--acme-email "$ACME_EMAIL")
[[ -n "$NODE_ID" ]] && INIT_ARGS+=(--node-id "$NODE_ID")
[[ -n "$NODE_NAME" ]] && INIT_ARGS+=(--node-name "$NODE_NAME")
[[ -n "$REGION" ]] && INIT_ARGS+=(--region "$REGION")
[[ -n "$CONTROL_PLANE_URL" ]] && INIT_ARGS+=(--control-plane-url "$CONTROL_PLANE_URL")
[[ -n "$CONTROL_PLANE_TOKEN" ]] && INIT_ARGS+=(--control-plane-token "$CONTROL_PLANE_TOKEN")
[[ -n "$API_TOKEN" ]] && INIT_ARGS+=(--token "$API_TOKEN")
[[ -n "$ALLOWED_IPS" ]] && INIT_ARGS+=(--allowed-ips "$ALLOWED_IPS")
[[ "$FORCE" -eq 1 ]] && INIT_ARGS+=(--force)

INIT_OUT="$("$AGENT_INSTALL_BIN" "${INIT_ARGS[@]}")"

# Extract resolved token from config file
RESOLVED_TOKEN="$(grep -E '^token\s*=' "$CONFIG_PATH" | head -n1 | cut -d'"' -f2 || true)"

# 5. Enable and start systemd service
systemctl enable --now singbox-agent.service

API_PORT="${API_LISTEN##*:}"
NODE_URL="https://${PUBLIC_HOST}:${API_PORT}"
EFFECTIVE_NODE_ID="${NODE_ID:-$PUBLIC_HOST}"

J_NODE_ID="$(json_escape "$EFFECTIVE_NODE_ID")"
J_PUBLIC_HOST="$(json_escape "$PUBLIC_HOST")"
J_NODE_URL="$(json_escape "$NODE_URL")"
J_TOKEN="$(json_escape "$RESOLVED_TOKEN")"
J_PROTOCOL="$(json_escape "$PROTOCOL")"
J_REGION="$(json_escape "$REGION")"
J_SB_VER="$(json_escape "$SINGBOX_VERSION")"

# 6. Optional panel auto-registration callback
if [[ -n "$REGISTER_URL" ]]; then
  REG_PAYLOAD="{\"node_id\":\"${J_NODE_ID}\",\"public_host\":\"${J_PUBLIC_HOST}\",\"api_url\":\"${J_NODE_URL}\",\"api_token\":\"${J_TOKEN}\",\"protocol\":\"${J_PROTOCOL}\",\"region\":\"${J_REGION}\",\"traffic_multiplier\":${TRAFFIC_MULTIPLIER}}"
  REG_ARGS=(-fsSL -X POST -H "Content-Type: application/json" -d "$REG_PAYLOAD")
  [[ -n "$REGISTER_TOKEN" ]] && REG_ARGS+=(-H "Authorization: Bearer ${REGISTER_TOKEN}")
  curl "${REG_ARGS[@]}" "$REGISTER_URL" >/dev/null
fi

if [[ "$JSON_OUTPUT" -eq 1 ]]; then
  printf '{"ok":true,"node_id":"%s","public_host":"%s","api_url":"%s","api_token":"%s","protocol":"%s","singbox_version":"%s"}\n' \
    "$J_NODE_ID" "$J_PUBLIC_HOST" "$J_NODE_URL" "$J_TOKEN" "$J_PROTOCOL" "$J_SB_VER"
else
  echo "$INIT_OUT"
  echo "Service       : active (systemctl status singbox-agent)"
  echo "API Endpoint  : ${NODE_URL}"
fi
