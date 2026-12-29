#!/usr/bin/env bash
set -euo pipefail

# ================= 可覆盖的默认配置 =================
BASE_URL="${BASE_URL:-https://github.com/huaheshikai/note_markdown/raw/refs/heads/main}"
CONTROL_PLANE_URL="${CONTROL_PLANE_URL:-https://api.321122.xyz:8443/api/v1/internal/nodes/heartbeat}"
BACKEND_IP="${BACKEND_IP:-179.255.106.25}"
CP_TOKEN="${CP_TOKEN:-}"
PUBLIC_HOST="${PUBLIC_HOST:-}"
NODE_ID="${NODE_ID:-}"
API_PORT="${API_PORT:-}"
SS_LISTEN="${SS_LISTEN:-}"
HEARTBEAT_SECS="${HEARTBEAT_SECS:-30}"
OFFLINE_FALLBACK_SECS="${OFFLINE_FALLBACK_SECS:-120}"
DRY_RUN=0
FORCE=0

usage() {
  cat <<'EOF'
用法:
  CP_TOKEN="<ControlPlaneToken>" bash auto-migrate.sh [选项]

选项:
  --cp-token <TOKEN>       Control Plane Token（也可用环境变量 CP_TOKEN）
  --public-host <IP|DOM>   手动指定公网 IP 或域名（默认自动识别）
  --node-id <ID>           手动指定 node_id（默认 node-<IP>）
  --api-port <PORT>        手动指定管理端口（默认 8443，冲突自动用 18443）
  --ss-listen <ADDR>       手动指定 SS-2022 监听地址（默认自动识别并去括号）
  --dry-run                仅下载、识别环境并打印迁移计划，不改动服务
  --force                  允许覆盖已存在的 /etc/singbox-agent/agent.toml
  -h, --help               显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cp-token) CP_TOKEN="$2"; shift 2 ;;
    --public-host) PUBLIC_HOST="$2"; shift 2 ;;
    --node-id) NODE_ID="$2"; shift 2 ;;
    --api-port) API_PORT="$2"; shift 2 ;;
    --ss-listen) SS_LISTEN="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 1 ;;
  esac
done

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR ]\033[0m %s\n' "$*" >&2; }

if [[ "$EUID" -ne 0 ]]; then
  err "请使用 root 权限运行本脚本。"
  exit 1
fi

if [[ "$DRY_RUN" -eq 0 && -z "$CP_TOKEN" ]]; then
  err "缺少 CP_TOKEN！请通过环境变量 CP_TOKEN=... 或 --cp-token <TOKEN> 传入。"
  exit 1
fi

if [[ "$DRY_RUN" -eq 0 && "$FORCE" -eq 0 && -f /etc/singbox-agent/agent.toml ]]; then
  err "检测到 /etc/singbox-agent/agent.toml 已存在（可能已迁移过）。如需强制重装请加 --force。"
  exit 1
fi

if [[ ! -f /etc/x-ui/x-ui.db ]]; then
  err "未找到 /etc/x-ui/x-ui.db，确认本机运行了 3x-ui。"
  exit 1
fi

# ================= 1. 下载工具 =================
log "下载 install.sh / migrate-3xui / singbox-agent ..."
curl -fsSL --retry 3 -o /tmp/install.sh    "${BASE_URL}/install.sh"
curl -fsSL --retry 3 -o /tmp/migrate-3xui  "${BASE_URL}/migrate-3xui"
curl -fsSL --retry 3 -o /tmp/singbox-agent "${BASE_URL}/singbox-agent"
chmod +x /tmp/install.sh /tmp/migrate-3xui /tmp/singbox-agent

AGENT_SHA="$(sha256sum /tmp/singbox-agent | awk '{print $1}')"
log "singbox-agent SHA256: ${AGENT_SHA}"

# ================= 2. 备份 x-ui.db 并 Dry-Run 解析 =================
cp -f /etc/x-ui/x-ui.db /tmp/x-ui.db.bak
[[ -f /etc/x-ui/x-ui.db-wal ]] && cp -f /etc/x-ui/x-ui.db-wal /tmp/x-ui.db.bak-wal || true

log "分析 /tmp/x-ui.db.bak 迁移计划 ..."
/tmp/migrate-3xui \
  --db /tmp/x-ui.db.bak \
  --traffic-mode ignore \
  --sync-version 1 \
  --dump-json /tmp/migrate-plan.json

# 解析计划 JSON（优先 python3，兼容无 python3 的精简系统）
DETECTED_VLESS_LISTEN=""
DETECTED_VLESS_SNI=""
DETECTED_SS_LISTEN=""
PURE_SS="false"

if command -v python3 >/dev/null 2>&1; then
  eval "$(python3 - <<'PY'
import json, shlex
plan = json.load(open('/tmp/migrate-plan.json'))
s = plan.get('summary') or {}
vless_listen = ''
vless_sni = ''
ss_listen = ''
for inb in s.get('inbounds') or []:
    proto = str(inb.get('protocol') or '')
    if proto == 'vless-reality' and not vless_listen:
        vless_listen = str(inb.get('listen') or '').strip()
        vless_sni = str(inb.get('sni') or '').strip()
    elif proto.startswith('2022-') and not ss_listen:
        ss_listen = str(inb.get('listen') or '').strip()
print(f"DETECTED_VLESS_LISTEN={shlex.quote(vless_listen)}")
print(f"DETECTED_VLESS_SNI={shlex.quote(vless_sni)}")
print(f"DETECTED_SS_LISTEN={shlex.quote(ss_listen)}")
print(f"PURE_SS={'true' if s.get('pure_ss2022_node') else 'false'}")
PY
)"
else
  grep -q '"pure_ss2022_node": true' /tmp/migrate-plan.json && PURE_SS="true" || true
  DETECTED_SS_LISTEN="$(awk '/"protocol": "2022-/{f=1} f && /"listen":/{gsub(/.*"listen": "|",?/,""); print; exit}' /tmp/migrate-plan.json || true)"
  DETECTED_VLESS_LISTEN="$(awk '/"protocol": "vless-reality"/{f=1} f && /"listen":/{gsub(/.*"listen": "|",?/,""); print; exit}' /tmp/migrate-plan.json || true)"
fi

# 自动识别 PUBLIC_HOST
if [[ -z "$PUBLIC_HOST" ]]; then
  CLEAN_VLESS_LISTEN="${DETECTED_VLESS_LISTEN#[}"
  CLEAN_VLESS_LISTEN="${CLEAN_VLESS_LISTEN%]}"
  if [[ -n "$CLEAN_VLESS_LISTEN" && "$CLEAN_VLESS_LISTEN" != "0.0.0.0" && "$CLEAN_VLESS_LISTEN" != "::" && "$CLEAN_VLESS_LISTEN" != "127.0.0.1" ]]; then
    PUBLIC_HOST="$CLEAN_VLESS_LISTEN"
  else
    PUBLIC_HOST="$(curl -4fsSL --max-time 6 https://api.ipify.org || curl -4fsSL --max-time 6 https://ifconfig.me || true)"
    PUBLIC_HOST="$(echo "$PUBLIC_HOST" | tr -d '[:space:]')"
  fi
fi
if [[ -z "$PUBLIC_HOST" ]]; then
  err "无法自动识别公网 IP，请使用 --public-host 手动指定。"
  exit 1
fi

[[ -z "$NODE_ID" ]] && NODE_ID="node-${PUBLIC_HOST//./-}"

# 自动识别空闲管理端口（8443 被占用时自动换 18443）
if [[ -z "$API_PORT" ]]; then
  if ss -tln 2>/dev/null | grep -qE ':8443\b'; then
    API_PORT="18443"
    warn "检测到 8443 端口已被占用（可能是后端同机），自动改用管理端口 ${API_PORT}"
  else
    API_PORT="8443"
  fi
fi

# 自动识别 allowed_ips（同机后端 / Docker 环境自动放行 172.16.0.0/12）
ALLOWED_IPS="127.0.0.1/32,${BACKEND_IP}/32"
if [[ "$PUBLIC_HOST" == "$BACKEND_IP" || "$API_PORT" != "8443" ]] || command -v docker >/dev/null 2>&1; then
  ALLOWED_IPS="127.0.0.1/32,172.16.0.0/12,${BACKEND_IP}/32"
fi

# 自动处理 SS-2022 IPv6 中括号与网卡绑定检测
if [[ -z "$SS_LISTEN" && -n "$DETECTED_SS_LISTEN" ]]; then
  CLEAN_SS="${DETECTED_SS_LISTEN#[}"
  CLEAN_SS="${CLEAN_SS%]}"
  if [[ "$CLEAN_SS" == *:* && "$CLEAN_SS" != "::" ]]; then
    if ip -6 addr show 2>/dev/null | grep -Fq " ${CLEAN_SS}/"; then
      SS_LISTEN="$CLEAN_SS"
    else
      warn "IPv6 ${CLEAN_SS} 未直接绑定在网卡上，自动回退为 --ss-listen ::"
      SS_LISTEN="::"
    fi
  elif [[ "$DETECTED_SS_LISTEN" == \[*\] ]]; then
    SS_LISTEN="$CLEAN_SS"
  fi
fi

echo ""
echo "=========== 自动识别结果 ==========="
echo "PUBLIC_HOST : ${PUBLIC_HOST}"
echo "NODE_ID     : ${NODE_ID}"
echo "API_PORT    : ${API_PORT}"
echo "ALLOWED_IPS : ${ALLOWED_IPS}"
echo "SS_LISTEN   : ${SS_LISTEN:-<沿用原配置>}"
echo "PURE_SS2022 : ${PURE_SS}"
[[ -n "$DETECTED_VLESS_SNI" ]] && echo "VLESS_SNI   : ${DETECTED_VLESS_SNI}"
echo "===================================="

if [[ -n "$DETECTED_VLESS_SNI" ]] && ! getent hosts "$DETECTED_VLESS_SNI" >/dev/null 2>&1; then
  warn "注意：当前 SNI '${DETECTED_VLESS_SNI}' 无 DNS 解析（可能是证书 SAN）。迁移后请勿在面板「基础入站」直接点保存，如需修改请改用有 DNS 的域名（如 www.nvidia.com）。"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  log "Dry-run 完成，未对系统做任何修改。"
  exit 0
fi

# ================= 3. 失败自动回滚保护 =================
XUI_WAS_ACTIVE=0
MIGRATION_OK=0
if systemctl is-active --quiet x-ui 2>/dev/null; then
  XUI_WAS_ACTIVE=1
fi

rollback() {
  local code=$?
  if [[ "$MIGRATION_OK" -eq 0 ]]; then
    err "迁移过程出错（exit=${code}），开始自动回滚 ..."
    systemctl stop singbox-agent 2>/dev/null || true
    if [[ "$XUI_WAS_ACTIVE" -eq 1 ]]; then
      systemctl start x-ui 2>/dev/null || true
      warn "已自动恢复 x-ui 运行！"
    fi
  fi
}
trap rollback ERR

# ================= 4. 停 x-ui & 安装 singbox-agent =================
if [[ "$XUI_WAS_ACTIVE" -eq 1 ]]; then
  log "停止 x-ui（保留原程序与数据库以便随时回滚）..."
  systemctl stop x-ui
fi

INSTALL_ARGS=(
  --agent-bin /tmp/singbox-agent
  --protocol vless-reality
  --public-host "${PUBLIC_HOST}"
  --api-listen "0.0.0.0:${API_PORT}"
  --tls-mode self-signed
  --cluster-mode managed
  --node-id "${NODE_ID}"
  --control-plane-url "${CONTROL_PLANE_URL}"
  --control-plane-token "${CP_TOKEN}"
  --allowed-ips "${ALLOWED_IPS}"
  --json
)
[[ "$FORCE" -eq 1 ]] && INSTALL_ARGS+=(--force)

log "安装并初始化 singbox-agent ..."
bash /tmp/install.sh "${INSTALL_ARGS[@]}"

# 调优心跳并重启
sed -i \
  -e "s/^heartbeat_interval_secs = .*/heartbeat_interval_secs = ${HEARTBEAT_SECS}/" \
  -e "s/^offline_fallback_secs = .*/offline_fallback_secs = ${OFFLINE_FALLBACK_SECS}/" \
  /etc/singbox-agent/agent.toml
systemctl restart singbox-agent

# 等待管理 API 就绪（最多 10 秒）
for _ in $(seq 1 20); do
  if curl -sk --max-time 1 "https://127.0.0.1:${API_PORT}/api/v1/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

# ================= 5. 灌入 3x-ui 原入站与用户原密钥 =================
API_TOKEN="$(grep -E '^token\s*=' /etc/singbox-agent/agent.toml | head -n1 | cut -d'"' -f2)"
if [[ -z "$API_TOKEN" ]]; then
  err "无法从 /etc/singbox-agent/agent.toml 读取 API Token"
  exit 1
fi

MIGRATE_ARGS=(
  --db /tmp/x-ui.db.bak
  --api "https://127.0.0.1:${API_PORT}"
  --token "${API_TOKEN}"
  --insecure
  --public-host "${PUBLIC_HOST}"
  --outbound-tag direct
  --traffic-mode ignore
  --sync-version 1
  --apply
)
[[ -n "$SS_LISTEN" ]] && MIGRATE_ARGS+=(--ss-listen "${SS_LISTEN}")
[[ "$PURE_SS" == "true" ]] && MIGRATE_ARGS+=(--disable-unused-base)

log "灌入原 3x-ui 入站配置与用户 UUID / SS-2022 密钥 ..."
/tmp/migrate-3xui "${MIGRATE_ARGS[@]}"

# ================= 6. 验收 =================
sleep 3
SB_PID="$(pidof sing-box || true)"
if [[ -z "$SB_PID" ]]; then
  err "sing-box 未处于运行状态！请查看 journalctl -u singbox-agent -n 40"
  exit 1
fi

MIGRATION_OK=1
echo ""
log "迁移成功！进程与端口验收："
ps -o pid,pcpu,pmem,etime -p "${SB_PID}"
ss -tunlp | grep -E "sing-box|:${API_PORT}\b" || true

echo ""
echo "========================================"
echo " UUDB「后台列表」原地编辑填入以下信息："
echo " 面板地址 : https://${PUBLIC_HOST}:${API_PORT}"
echo " API Token: ${API_TOKEN}"
echo " Node ID  : ${NODE_ID}"
echo "========================================"
echo "下一步：在面板保存后进入「节点管理」→「用集群 CA 一键签发并热推证书」→「一键对账用户」。"
echo "如需回滚：systemctl stop singbox-agent && systemctl start x-ui"
