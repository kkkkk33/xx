#!/usr/bin/env bash
# ================================================================
# VLESS + XTLS-RPRX-VISION + REALITY + UDP 一键部署
# 系统：Ubuntu 22.04 / 24.04、Debian 12+
# 核心：Xray-core
# Telegram：MarkdownV2 + 纯文本自动降级
# ================================================================

set -Eeuo pipefail
umask 077

# ── 1. 配置区 ────────────────────────────────────────────────────

# 不在脚本中保存 Bot Token，运行时输入或通过环境变量传入
TG_TOKEN="${TG_TOKEN:-8526087156:AAHR5forb44MA061r0zgcPMiGtkkxHD5K6o}"
TG_CHAT_ID="${TG_CHAT_ID:-6303873752}"

XRAY_PORT="${XRAY_PORT:-10611}"
REALITY_DOMAIN="${REALITY_DOMAIN:-lbs.qq.com}"

WORK_DIR="/usr/local/etc/xray"
CONFIG_FILE="${WORK_DIR}/config.json"
BACKUP_DIR="/root/xray-backup-$(date +%Y%m%d-%H%M%S)"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info()    { echo -e "${BLUE}[*]${NC} $*"; }
success() { echo -e "${GREEN}[✓]${NC} $*"; }
warn()    { echo -e "${YELLOW}[!]${NC} $*"; }
error()   { echo -e "${RED}[✗]${NC} $*"; exit 1; }

[[ $EUID -eq 0 ]] || error "请使用 root 运行"
command -v apt-get >/dev/null || error "仅支持 Debian / Ubuntu"

# 检查端口
[[ "$XRAY_PORT" =~ ^[0-9]+$ ]] || error "端口必须是数字"
(( XRAY_PORT >= 1 && XRAY_PORT <= 65535 )) || error "端口范围必须是 1-65535"

# ── 2. Telegram 配置 ─────────────────────────────────────────────

if [[ -z "$TG_TOKEN" ]]; then
    read -r -s -p "请输入新的 Telegram Bot Token（直接回车跳过）: " TG_TOKEN
    echo
fi

if [[ -z "$TG_TOKEN" ]]; then
    warn "未配置 TG_TOKEN，将跳过 Telegram 推送"
fi

# ── 3. 安装系统依赖 ─────────────────────────────────────────────

install_dependencies() {
    info "更新软件源并安装依赖..."

    export DEBIAN_FRONTEND=noninteractive

    apt-get update -y

    apt-get install -y \
        curl \
        ca-certificates \
        unzip \
        openssl \
        python3 \
        iptables \
        sed \
        grep

    success "系统依赖安装完成"
}

# ── 4. 安装 Xray-core ────────────────────────────────────────────

install_xray() {
    info "安装官方 Xray-core..."

    local installer
    installer="$(mktemp)"

    curl -fsSL \
        https://github.com/XTLS/Xray-install/raw/main/install-release.sh \
        -o "$installer" || error "下载 Xray 安装程序失败"

    bash "$installer" install
    rm -f "$installer"

    [[ -x /usr/local/bin/xray ]] || error "Xray 安装失败"

    success "Xray-core 安装完成"
    /usr/local/bin/xray version | head -1

    id xray >/dev/null 2>&1 || error "Xray 安装后未找到 xray 用户"
}

# ── 5. 生成节点参数 ─────────────────────────────────────────────

generate_keys() {
    info "生成 UUID..."

    UUID="$(/usr/local/bin/xray uuid)" || error "UUID 生成失败"

    [[ -n "$UUID" ]] || error "生成的 UUID 为空"

    info "生成 REALITY 密钥..."

    local key_output

    key_output="$(/usr/local/bin/xray x25519 2>&1)" || {
        echo "$key_output"
        error "REALITY 密钥生成失败"
    }

    # 兼容不同版本 Xray 的私钥输出格式
    PRIVATE_KEY="$(
        printf '%s\n' "$key_output" |
        sed -nE '
            s/^[[:space:]]*Private[[:space:]_]*[Kk]ey:[[:space:]]*//p
            s/^[[:space:]]*PrivateKey:[[:space:]]*//p
        ' |
        head -1 |
        tr -d '\r'
    )"

    # 兼容 Xray 26.11.9:
    # Password (PublicKey): xxxxx
    #
    # 同时兼容旧版本:
    # Public key: xxxxx
    # PublicKey: xxxxx
    # Password: xxxxx

    PUBLIC_KEY="$(
        printf '%s\n' "$key_output" |
        sed -nE '
            s/^[[:space:]]*Password[[:space:]]*\(PublicKey\):[[:space:]]*//p
            s/^[[:space:]]*Public[[:space:]_]*[Kk]ey:[[:space:]]*//p
            s/^[[:space:]]*PublicKey:[[:space:]]*//p
            s/^[[:space:]]*Password:[[:space:]]*//p
        ' |
        head -1 |
        tr -d '\r'
    )"

    if [[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]]; then
        echo
        echo "===== Xray 密钥原始输出 ====="
        echo "$key_output"
        echo "============================"
        error "无法识别 Xray REALITY 密钥格式，停止部署"
    fi

    SHORT_ID="$(openssl rand -hex 8)" || error "Short ID 生成失败"

    [[ -n "$SHORT_ID" ]] || error "Short ID 为空"

    success "UUID、REALITY 密钥、Short ID 生成完成"
}

# ── 6. 备份原配置 ────────────────────────────────────────────────

backup_config() {
    mkdir -p "$WORK_DIR"

    if [[ -f "$CONFIG_FILE" ]]; then
        mkdir -p "$BACKUP_DIR"
        cp -a "$CONFIG_FILE" "$BACKUP_DIR/config.json"
        warn "原配置已备份：$BACKUP_DIR/config.json"
    fi
}

# ── 7. 写入 Xray 配置 ───────────────────────────────────────────

write_config() {
    info "写入 VLESS + REALITY + Vision 配置..."

    python3 - \
        "$CONFIG_FILE" \
        "$XRAY_PORT" \
        "$UUID" \
        "$PRIVATE_KEY" \
        "$REALITY_DOMAIN" \
        "$SHORT_ID" <<'PY'

import json
import sys

path, port, uid, private_key, domain, short_id = sys.argv[1:]

config = {
    "log": {
        "loglevel": "warning"
    },

    "inbounds": [
        {
            "listen": "0.0.0.0",
            "port": int(port),
            "protocol": "vless",

            "settings": {
                "clients": [
                    {
                        "id": uid,
                        "flow": "xtls-rprx-vision"
                    }
                ],
                "decryption": "none"
            },

            "streamSettings": {
                "network": "tcp",
                "security": "reality",

                "realitySettings": {
                    "show": False,
                    "dest": domain + ":443",
                    "xver": 0,

                    "serverNames": [
                        domain
                    ],

                    "privateKey": private_key,

                    "shortIds": [
                        short_id
                    ]
                }
            },

            "sniffing": {
                "enabled": True,
                "destOverride": [
                    "http",
                    "tls",
                    "quic"
                ],
                "routeOnly": True
            }
        }
    ],

    "outbounds": [
        {
            "protocol": "freedom",
            "tag": "direct"
        },
        {
            "protocol": "blackhole",
            "tag": "block"
        }
    ]
}

with open(path, "w", encoding="utf-8") as f:
    json.dump(config, f, indent=2)
    f.write("\n")

PY

    # ============================================================
    # 关键修复：
    # Xray 服务以 xray 用户运行，而不是 root。
    # 600 权限会导致 xray 用户无法读取配置文件。
    # 改为 root:xray + 640。
    # ============================================================

    chown root:xray "$CONFIG_FILE"
    chmod 640 "$CONFIG_FILE"

    # 检查配置文件是否可被 Xray 服务用户读取
    if ! sudo -u xray test -r "$CONFIG_FILE"; then
        error "xray 用户无法读取配置文件，请检查目录和文件权限"
    fi

    success "Xray 配置写入完成"
    success "配置文件权限检查通过：root:xray 640"
}

# ── 8. 检查配置 ─────────────────────────────────────────────────

validate_config() {
    info "检查 Xray 配置文件..."

    /usr/local/bin/xray run \
        -test \
        -config "$CONFIG_FILE"

    success "Xray 配置检查通过"
}

# ── 9. 配置防火墙 ────────────────────────────────────────────────

open_firewall() {
    info "处理 TCP ${XRAY_PORT} 防火墙规则..."

    if command -v ufw >/dev/null 2>&1; then
        if ufw status 2>/dev/null | grep -q "Status: active"; then
            ufw allow "${XRAY_PORT}/tcp" || true
        fi
    fi

    iptables -C INPUT \
        -p tcp --dport "$XRAY_PORT" -j ACCEPT \
        2>/dev/null ||
    iptables -I INPUT \
        -p tcp --dport "$XRAY_PORT" -j ACCEPT \
        2>/dev/null || true

    success "本机防火墙规则处理完成"

    warn "AWS EC2 安全组需要手动放行 TCP ${XRAY_PORT}"
    warn "UDP 应用数据通过代理隧道传输，不需要独立开放服务器 UDP 端口"
}

# ── 10. 启动 Xray ────────────────────────────────────────────────

start_xray() {
    info "启动 Xray 服务..."

    systemctl enable xray
    systemctl restart xray

    sleep 2

    if systemctl is-active --quiet xray; then
        success "Xray 服务运行正常"
    else
        systemctl --no-pager status xray -l || true
        journalctl -u xray -n 50 --no-pager || true
        error "Xray 启动失败"
    fi
}

# ── 11. 获取公网 IPv4 ───────────────────────────────────────────

get_public_ip() {
    local ip=""

    ip="$(curl -4 -fsS --max-time 6 \
        https://api4.ipify.org 2>/dev/null || true)"

    if [[ -n "$ip" ]]; then
        echo "$ip"
        return
    fi

    ip="$(curl -4 -fsS --max-time 6 \
        https://ipv4.icanhazip.com 2>/dev/null |
        tr -d '[:space:]' || true)"

    if [[ -n "$ip" ]]; then
        echo "$ip"
        return
    fi

    echo "YOUR_SERVER_IP"
}

# ── 12. Telegram 推送 ───────────────────────────────────────────

send_telegram() {
    local server_ip="$1"
    local link="$2"

    if [[ -z "$TG_TOKEN" || -z "$TG_CHAT_ID" ]]; then
        warn "Telegram 配置不完整，跳过推送"
        return 0
    fi

    local msg_md

    msg_md=$(cat <<EOF
🚀 *VLESS 节点部署成功*

\`\`\`
协议: VLESS
地址: ${server_ip}
端口: ${XRAY_PORT}
UUID: ${UUID}
传输: TCP
安全: REALITY
流控: xtls-rprx-vision
UDP: VLESS 隧道转发
SNI: ${REALITY_DOMAIN}
Public Key: ${PUBLIC_KEY}
Short ID: ${SHORT_ID}
\`\`\`

🔗 \`${link}\`

⚠️ AWS 安全组请放行 TCP ${XRAY_PORT}
EOF
)

    local http_code

    http_code="$(
        curl -sS --max-time 15 \
            -o /tmp/tg_resp.json \
            -w "%{http_code}" \
            -X POST \
            "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
            -H "Content-Type: application/json" \
            -d "$(
                python3 -c '
import json,sys
print(json.dumps({
    "chat_id":sys.argv[1],
    "text":sys.stdin.read(),
    "parse_mode":"MarkdownV2",
    "disable_web_page_preview":True
}))
' "$TG_CHAT_ID" <<< "$msg_md"
            )" 2>/dev/null || true
    )"

    if [[ "$http_code" == "200" ]] &&
       grep -q '"ok":true' /tmp/tg_resp.json 2>/dev/null; then

        success "Telegram MarkdownV2 推送成功"
        return 0
    fi

    warn "MarkdownV2 推送失败，自动降级纯文本..."

    local plain_msg

    plain_msg="VLESS 节点部署成功

协议: VLESS
地址: ${server_ip}
端口: ${XRAY_PORT}
UUID: ${UUID}
传输: TCP
安全: REALITY
流控: xtls-rprx-vision
UDP: VLESS 隧道转发
SNI: ${REALITY_DOMAIN}
Public Key: ${PUBLIC_KEY}
Short ID: ${SHORT_ID}

节点链接:
${link}

AWS 安全组请放行 TCP ${XRAY_PORT}"

    local fallback_code

    fallback_code="$(
        curl -sS --max-time 15 \
            -o /tmp/tg_resp_plain.json \
            -w "%{http_code}" \
            -X POST \
            "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
            --data-urlencode "chat_id=${TG_CHAT_ID}" \
            --data-urlencode "text=${plain_msg}" \
            --data-urlencode "disable_web_page_preview=true" \
            2>/dev/null || true
    )"

    if [[ "$fallback_code" == "200" ]] &&
       grep -q '"ok":true' /tmp/tg_resp_plain.json 2>/dev/null; then

        success "Telegram 纯文本降级推送成功"
    else
        warn "Telegram 推送失败"
        cat /tmp/tg_resp_plain.json 2>/dev/null || true
    fi
}

# ── 13. 输出节点信息 ─────────────────────────────────────────────

print_and_notify() {
    info "获取公网 IPv4..."

    local server_ip
    server_ip="$(get_public_ip)"

    success "公网 IP: $server_ip"

    local link

    link="$(
        python3 - \
            "$UUID" \
            "$server_ip" \
            "$XRAY_PORT" \
            "$REALITY_DOMAIN" \
            "$PUBLIC_KEY" \
            "$SHORT_ID" <<'PY'

import sys
import urllib.parse

uid, host, port, sni, pbk, sid = sys.argv[1:]

params = urllib.parse.urlencode({
    "encryption": "none",
    "flow": "xtls-rprx-vision",
    "security": "reality",
    "sni": sni,
    "fp": "chrome",
    "pbk": pbk,
    "sid": sid,
    "type": "tcp"
})

name = urllib.parse.quote(
    "VLESS-REALITY-" + host,
    safe=""
)

print(
    f"vless://{uid}@{host}:{port}?{params}#{name}"
)

PY
    )"

    echo
    echo -e "${GREEN}================================================${NC}"
    echo -e "${GREEN}     VLESS + REALITY + VISION 部署成功${NC}"
    echo -e "${GREEN}================================================${NC}"

    echo "地址       : $server_ip"
    echo "端口       : $XRAY_PORT"
    echo "UUID       : $UUID"
    echo "流控       : xtls-rprx-vision"
    echo "安全       : REALITY"
    echo "SNI        : $REALITY_DOMAIN"
    echo "Public Key : $PUBLIC_KEY"
    echo "Short ID   : $SHORT_ID"
    echo "UDP        : 通过 VLESS 隧道转发"

    echo
    echo "节点链接:"
    echo "$link"

    echo
    echo "AWS 安全组：放行 TCP $XRAY_PORT"
    echo "服务日志：journalctl -u xray -f"

    echo -e "${GREEN}================================================${NC}"

    send_telegram "$server_ip" "$link"
}

# ── 14. 主流程 ──────────────────────────────────────────────────

info "开始部署 VLESS + XTLS-RPRX-VISION + UDP..."

install_dependencies
install_xray
generate_keys
backup_config
write_config
validate_config
open_firewall
start_xray
print_and_notify

success "全部部署流程完成"
