#!/usr/bin/env bash
# ================================================================
# VLESS + REALITY + Vision 部署脚本（兼容优先版）
# 默认安装 Xray 26.6.27，规避 mihomo/Clash 的 REALITY 兼容问题
# ================================================================

set -Eeuo pipefail
umask 077

# ── 配置 ────────────────────────────────────────────────────────
TG_TOKEN="${TG_TOKEN:-8526087156:AAHR5forb44MA061r0zgcPMiGtkkxHD5K6o}"
TG_CHAT_ID="${TG_CHAT_ID:-6303873752}"

XRAY_PORT="${XRAY_PORT:-443}"
REALITY_DOMAIN="${REALITY_DOMAIN:-www.microsoft.com}"
XRAY_VERSION="${XRAY_VERSION:-26.6.27}"

WORK_DIR="/usr/local/etc/xray"
CONFIG_FILE="${WORK_DIR}/config.json"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[*]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
error() { echo -e "${RED}[✗]${NC} $*"; exit 1; }

[[ $EUID -eq 0 ]] || error "请使用 root 运行"
command -v apt-get >/dev/null || error "仅支持 Debian/Ubuntu"

# ── 安装依赖 ────────────────────────────────────────────────────
install_deps() {
    info "安装依赖..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null
    apt-get install -y curl unzip openssl python3 iptables util-linux >/dev/null
}

# ── 安装指定版本 Xray ───────────────────────────────────────────
install_xray() {
    info "安装 Xray ${XRAY_VERSION}（兼容 mihomo 的稳定版本）..."

    local zip="/tmp/xray-${XRAY_VERSION}.zip"
    local url="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/Xray-linux-64.zip"

    curl -fsSL "$url" -o "$zip" || error "下载 Xray 失败，请检查网络或版本号"

    unzip -o "$zip" xray -d /usr/local/bin/ >/dev/null
    chmod +x /usr/local/bin/xray
    rm -f "$zip"

    [[ -x /usr/local/bin/xray ]] || error "Xray 二进制安装失败"
    info "已安装：$(/usr/local/bin/xray version | head -1)"
}

# ── 生成参数 ────────────────────────────────────────────────────
generate_params() {
    info "生成 UUID、REALITY 密钥对、Short ID..."

    UUID="$(/usr/local/bin/xray uuid)"
    [[ -n "$UUID" ]] || error "UUID 生成失败"

    local key_out
    key_out="$(/usr/local/bin/xray x25519 2>&1)" || error "密钥生成失败：$key_out"

    PRIVATE_KEY="$(echo "$key_out" | grep -i 'private' | sed 's/.*: *//' | tr -d '\r')"
    PUBLIC_KEY="$(echo "$key_out" | grep -iE 'public|password' | sed 's/.*: *//' | tr -d '\r')"

    [[ -n "$PRIVATE_KEY" && -n "$PUBLIC_KEY" ]] || {
        echo "$key_out"
        error "无法解析密钥输出"
    }

    # 拒绝 hex 格式私钥（REALITY 需要 base64url）
    [[ ! "$PRIVATE_KEY" =~ ^[0-9a-fA-F]{64}$ ]] || error "私钥格式异常（hex），请检查 Xray 版本"

    SHORT_ID="$(openssl rand -hex 8)"
    [[ -n "$SHORT_ID" ]] || error "Short ID 生成失败"
}

# ── 写入配置 ────────────────────────────────────────────────────
write_config() {
    info "写入 Xray 配置..."

    mkdir -p "$WORK_DIR"

    python3 - "$CONFIG_FILE" "$XRAY_PORT" "$UUID" "$PRIVATE_KEY" "$REALITY_DOMAIN" "$SHORT_ID" <<'PY'
import json, sys
path, port, uid, priv, domain, sid = sys.argv[1:]

config = {
    "log": {"loglevel": "warning"},
    "inbounds": [{
        "listen": "0.0.0.0",
        "port": int(port),
        "protocol": "vless",
        "settings": {
            "clients": [{"id": uid, "flow": "xtls-rprx-vision"}],
            "decryption": "none"
        },
        "streamSettings": {
            "network": "tcp",
            "security": "reality",
            "realitySettings": {
                "show": False,
                "dest": domain + ":443",
                "xver": 0,
                "serverNames": [domain],
                "privateKey": priv,
                "shortIds": [sid]
            }
        },
        "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"], "routeOnly": True}
    }],
    "outbounds": [
        {"protocol": "freedom", "tag": "direct"},
        {"protocol": "blackhole", "tag": "block"}
    ]
}

with open(path, "w") as f:
    json.dump(config, f, indent=2)
    f.write("\n")
PY

    # Xray 服务以 xray 用户运行，权限必须允许读取
    chown root:xray "$CONFIG_FILE" 2>/dev/null || chown root:root "$CONFIG_FILE"
    chmod 640 "$CONFIG_FILE"

    # 验证 xray 用户可读（runuser 不依赖 sudo）
    runuser -u xray -- test -r "$CONFIG_FILE" 2>/dev/null || {
        # xray 用户可能不存在（旧版安装脚本差异），直接放宽到 root 可读
        warn "xray 用户读取校验跳过，放宽权限到 644"
        chmod 644 "$CONFIG_FILE"
    }

    info "配置文件写入完成"
}

# ── 校验配置 ────────────────────────────────────────────────────
validate_config() {
    info "校验配置..."
    /usr/local/bin/xray run -test -config "$CONFIG_FILE" >/dev/null 2>&1 || {
        /usr/local/bin/xray run -test -config "$CONFIG_FILE"
        error "配置校验失败"
    }
}

# ── 防火墙 ──────────────────────────────────────────────────────
setup_firewall() {
    info "放行 TCP ${XRAY_PORT}..."

    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "active"; then
        ufw allow "${XRAY_PORT}/tcp" >/dev/null 2>&1 || warn "ufw 规则添加失败"
    fi

    iptables -C INPUT -p tcp --dport "$XRAY_PORT" -j ACCEPT 2>/dev/null || \
        iptables -I INPUT -p tcp --dport "$XRAY_PORT" -j ACCEPT 2>/dev/null || \
        warn "iptables 规则添加失败（容器环境常见）"

    warn "云服务器安全组仍需手动放行 TCP ${XRAY_PORT}"
}

# ── 启动服务 ────────────────────────────────────────────────────
start_service() {
    info "启动 Xray..."

    systemctl enable xray >/dev/null 2>&1 || true
    systemctl restart xray
    sleep 2

    systemctl is-active --quiet xray || {
        systemctl --no-pager status xray -l || true
        journalctl -u xray -n 30 --no-pager || true
        error "Xray 启动失败"
    }
    info "Xray 运行中"
}

# ── 获取公网 IP ─────────────────────────────────────────────────
get_ip() {
    local ip
    ip="$(curl -4 -fsS --max-time 6 https://api4.ipify.org 2>/dev/null || true)"
    [[ -n "$ip" ]] || ip="$(curl -4 -fsS --max-time 6 https://ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]' || true)"
    echo "${ip:-YOUR_SERVER_IP}"
}

# ── TG 推送（保留的唯一推送方法） ───────────────────────────────
send_tg() {
    local ip="$1" link="$2"

    if [[ -z "$TG_TOKEN" || -z "$TG_CHAT_ID" ]]; then
        warn "未配置 TG_TOKEN/TG_CHAT_ID，跳过推送"
        return 0
    fi

    local msg="节点部署完成

地址: ${ip}
端口: ${XRAY_PORT}
UUID: ${UUID}
SNI: ${REALITY_DOMAIN}
公钥: ${PUBLIC_KEY}
Short ID: ${SHORT_ID}

链接:
${link}

注意：如果使用 mihomo/Clash 客户端，需要在 reality-opts 中手动添加：
support-x25519mlkem768: true"

    local tmp; tmp="$(mktemp)"
    local code
    code="$(curl -sS --max-time 15 -o "$tmp" -w "%{http_code}" \
        -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TG_CHAT_ID}" \
        --data-urlencode "text=${msg}" \
        --data-urlencode "disable_web_page_preview=true" 2>/dev/null || true)"

    if [[ "$code" == "200" ]] && grep -q '"ok":true' "$tmp" 2>/dev/null; then
        info "TG 推送成功"
    else
        warn "TG 推送失败"
        cat "$tmp" 2>/dev/null || true
    fi
    rm -f "$tmp"
}

# ── 输出 ────────────────────────────────────────────────────────
finish() {
    local ip; ip="$(get_ip)"

    local link
    link="vless://${UUID}@${ip}:${XRAY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_DOMAIN}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp#VLESS-REALITY-${ip}"

    echo
    echo "=========================================="
    echo "  部署完成"
    echo "=========================================="
    echo "地址      : $ip"
    echo "端口      : $XRAY_PORT"
    echo "UUID      : $UUID"
    echo "SNI       : $REALITY_DOMAIN"
    echo "公钥      : $PUBLIC_KEY"
    echo "Short ID  : $SHORT_ID"
    echo
    echo "链接:"
    echo "$link"
    echo
    echo "⚠️  mihomo/Clash 用户注意："
    echo "   如果连接失败（Timeout/认证失败），"
    echo "   请在客户端配置的 reality-opts 下添加："
    echo "   support-x25519mlkem768: true"
    echo "=========================================="

    send_tg "$ip" "$link"
}

# ── 主流程 ──────────────────────────────────────────────────────
install_deps
install_xray
generate_params
write_config
validate_config
setup_firewall
start_service
finish
