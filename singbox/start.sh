#!/usr/bin/env bash
export PATH="/usr/local/bin:/usr/bin:/bin:$PATH"
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

TYPE_ARG="${1:-}"
KEEP_MODE="${2:-}"
CONFIG_META="${SCRIPT_DIR}/singbox.json"
SB_CONFIG="${SCRIPT_DIR}/config.json"
SB_BIN="${SCRIPT_DIR}/serv00sb"
SB_LOG="${SCRIPT_DIR}/sing-box.log"
CERT_FILE="${SCRIPT_DIR}/cert.pem"
KEY_FILE="${SCRIPT_DIR}/private.key"
LIST_FILE="${SCRIPT_DIR}/list"
CLASH_FILE="${SCRIPT_DIR}/clash_proxies.yaml"

red()    { printf '\033[31m%s\033[0m\n' "$*"; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }

if [ ! -f "$CONFIG_META" ]; then
  red "错误：未找到 ${CONFIG_META}，请先运行 bash ~/serv00-play/fix_smallpl.sh 生成配置。"
  exit 1
fi

if [ ! -x "$SB_BIN" ]; then
  chmod +x "$SB_BIN" 2>/dev/null || true
  if [ ! -x "$SB_BIN" ]; then
    red "错误：未找到可执行文件 ${SB_BIN}，请确认 singbox 目录完整。"
    exit 1
  fi
fi

# 获取 small.pl / serv00 真实直连主 IP（排除 web / cache 反代专用 IP）
get_direct_ip() {
  local ip=""
  if command -v devil >/dev/null 2>&1; then
    ip=$(LC_ALL=C devil vhost list all 2>/dev/null \
      | grep -Eiv 'web[0-9]*\.|cache[0-9]*\.' \
      | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' \
      | grep -Ev '^(127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)' \
      | head -n 1)
  fi
  if [ -z "$ip" ]; then
    ip=$(curl -s4 --max-time 5 icanhazip.com 2>/dev/null | tr -d '[:space:]')
  fi
  printf '%s' "$ip"
}

# 判断当前证书是否为正规 CA 签发证书（签发者与主体不一致）
is_ca_cert() {
  [ -s "$CERT_FILE" ] || return 1
  local subj iss
  subj="$(openssl x509 -noout -subject -in "$CERT_FILE" 2>/dev/null | sed 's/^subject=//')"
  iss="$(openssl x509 -noout -issuer -in "$CERT_FILE" 2>/dev/null | sed 's/^issuer=//')"
  [ -n "$subj" ] && [ -n "$iss" ] && [ "$subj" != "$iss" ]
}

jq_val() {
  local expr="$1"
  jq -r "$expr // empty" "$CONFIG_META" 2>/dev/null | sed 's/^null$//'
}

# 读取配置字段
TYPE="${TYPE_ARG:-$(jq_val '.TYPE')}"
VMPORT="$(jq_val '.VMPORT')"
HY2IP="$(jq_val '.HY2IP')"
HY2PORT="$(jq_val '.HY2PORT')"
UUID="$(jq_val '.UUID')"
HY2PASS="$(jq_val '.HY2PASS')"
WSPATH="$(jq_val '.WSPATH')"
VMDOMAIN="$(jq_val '.VMDOMAIN // .DOMAIN // .ARGO_DOMAIN')"
HY2DOMAIN="$(jq_val '.HY2DOMAIN')"
HY2SNI="$(jq_val '.HY2SNI')"
ARGO_AUTH="$(jq_val '.ARGO_AUTH')"

if [ -z "$UUID" ]; then
  UUID="$(uuidgen | tr 'A-Z' 'a-z')"
fi
HY2_PASS="${HY2PASS:-$UUID}"

# 规范化 WebSocket 路径（去除 ?ed=2048 与多余斜杠）
WSPATH="${WSPATH%%\?*}"
WSPATH="/${WSPATH#/}"
[ "$WSPATH" = "/" ] && WSPATH="/serv00"

REAL_IP="$(get_direct_ip)"
if [ -z "$HY2IP" ] || [ "$HY2IP" = "::" ] || [ "$HY2IP" = "0.0.0.0" ] || [ "$HY2IP" = "null" ]; then
  HY2IP="$REAL_IP"
fi
NODE_HOST="${HY2DOMAIN:-$HY2IP}"

if [ -n "$HY2DOMAIN" ]; then
  HY2_SNI="${HY2SNI:-$HY2DOMAIN}"
else
  HY2_SNI="${HY2SNI:-www.bing.com}"
fi

# 证书不存在时自动签发 ECDSA 自签证书（绝对路径）
ensure_cert() {
  if [ ! -s "$CERT_FILE" ] || [ ! -s "$KEY_FILE" ]; then
    yellow "未检测到已有证书，正在生成自签证书 (CN=${HY2_SNI})..."
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 \
      -keyout "$KEY_FILE" -out "$CERT_FILE" \
      -subj "/CN=${HY2_SNI}" \
      -addext "subjectAltName=DNS:${HY2_SNI}" \
      -days 3650 >/dev/null 2>&1 \
    || openssl req -x509 -nodes -newkey rsa:2048 \
      -keyout "$KEY_FILE" -out "$CERT_FILE" \
      -subj "/CN=${HY2_SNI}" \
      -days 3650 >/dev/null 2>&1
    chmod 600 "$KEY_FILE" 2>/dev/null || true
  fi
}

# 生成跨内核与跨客户端兼容的 sing-box config.json
build_config() {
  local inbounds_json=""
  local has_inbound=0

  if [[ "$VMPORT" =~ ^[0-9]+$ ]] && [ "$VMPORT" -gt 0 ]; then
    local vmess_block
    vmess_block=$(cat <<EOF
    {
      "type": "vmess",
      "tag": "vmess-ws-in",
      "listen": "0.0.0.0",
      "listen_port": ${VMPORT},
      "users": [
        {
          "uuid": "${UUID}",
          "alterId": 0
        }
      ],
      "transport": {
        "type": "ws",
        "path": "${WSPATH}"
      }
    }
EOF
)
    inbounds_json="${vmess_block}"
    has_inbound=1
  fi

  if [[ "$HY2PORT" =~ ^[0-9]+$ ]] && [ "$HY2PORT" -gt 0 ]; then
    ensure_cert
    local hy2_block
    hy2_block=$(cat <<EOF
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "0.0.0.0",
      "listen_port": ${HY2PORT},
      "users": [
        {
          "password": "${HY2_PASS}"
        }
      ],
      "ignore_client_bandwidth": false,
      "tls": {
        "enabled": true,
        "alpn": [
          "h3"
        ],
        "certificate_path": "${CERT_FILE}",
        "key_path": "${KEY_FILE}"
      }
    }
EOF
)
    if [ "$has_inbound" -eq 1 ]; then
      inbounds_json="${inbounds_json},
${hy2_block}"
    else
      inbounds_json="${hy2_block}"
    fi
    has_inbound=1
  fi

  if [ "$has_inbound" -eq 0 ]; then
    red "错误：singbox.json 中 VMPORT 和 HY2PORT 均未配置有效端口。"
    exit 1
  fi

  cat > "$SB_CONFIG" <<EOF
{
  "log": {
    "disabled": false,
    "level": "warn",
    "output": "${SB_LOG}",
    "timestamp": true
  },
  "inbounds": [
${inbounds_json}
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF
}

# 导出标准分享链接 (list) 与 Clash/Mihomo 节点片段 (clash_proxies.yaml)
export_links() {
  local host_tag
  host_tag="$(hostname -s 2>/dev/null || echo 'smallpl')"
  local hy2_pass_enc
  hy2_pass_enc="$(printf '%s' "$HY2_PASS" | jq -sRr @uri)"

  : > "$LIST_FILE"
  cat > "$CLASH_FILE" <<EOF
proxies:
EOF

  if [[ "$HY2PORT" =~ ^[0-9]+$ ]] && [ "$HY2PORT" -gt 0 ]; then
    if is_ca_cert; then
      # 正规 CA 证书模式：无 insecure 参数，Xray 26+ 与 sing-box 零警告直连
      local hy2_url="hysteria2://${hy2_pass_enc}@${NODE_HOST}:${HY2PORT}?sni=${HY2_SNI}&alpn=h3#${host_tag}-hy2"
      printf '%s\n' "$hy2_url" >> "$LIST_FILE"

      cat >> "$CLASH_FILE" <<EOF
  - name: "${host_tag}-hy2"
    type: hysteria2
    server: "${NODE_HOST}"
    port: ${HY2PORT}
    password: "${HY2_PASS}"
    sni: "${HY2_SNI}"
    alpn:
      - h3
    skip-cert-verify: false
    up: "50 Mbps"
    down: "200 Mbps"
EOF
    else
      # 自签证书兜底模式：附带 64 位 pinSHA256 兼容 Xray 26+
      local cert_sha256
      cert_sha256="$(openssl x509 -noout -fingerprint -sha256 -in "$CERT_FILE" 2>/dev/null | cut -d= -f2 | tr -d ':' | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
      local hy2_url="hysteria2://${hy2_pass_enc}@${NODE_HOST}:${HY2PORT}?sni=${HY2_SNI}&alpn=h3&pinSHA256=${cert_sha256}#${host_tag}-hy2"
      printf '%s\n' "$hy2_url" >> "$LIST_FILE"

      cat >> "$CLASH_FILE" <<EOF
  - name: "${host_tag}-hy2"
    type: hysteria2
    server: "${NODE_HOST}"
    port: ${HY2PORT}
    password: "${HY2_PASS}"
    sni: "${HY2_SNI}"
    alpn:
      - h3
    skip-cert-verify: true
    up: "50 Mbps"
    down: "200 Mbps"
EOF
    fi
  fi

  if [[ "$VMPORT" =~ ^[0-9]+$ ]] && [ "$VMPORT" -gt 0 ]; then
    if [ -n "$VMDOMAIN" ]; then
      local vmess_json vmess_b64
      vmess_json=$(cat <<EOF
{"v":"2","ps":"${host_tag}-vmess-tls","add":"${VMDOMAIN}","port":"443","id":"${UUID}","aid":"0","scy":"auto","net":"ws","type":"none","host":"${VMDOMAIN}","path":"${WSPATH}","tls":"tls","sni":"${VMDOMAIN}","alpn":"http/1.1"}
EOF
)
      vmess_b64=$(printf '%s' "$vmess_json" | base64 | tr -d '\r\n')
      printf 'vmess://%s\n' "$vmess_b64" >> "$LIST_FILE"

      cat >> "$CLASH_FILE" <<EOF
  - name: "${host_tag}-vmess-tls"
    type: vmess
    server: "${VMDOMAIN}"
    port: 443
    uuid: "${UUID}"
    alterId: 0
    cipher: auto
    tls: true
    servername: "${VMDOMAIN}"
    skip-cert-verify: false
    network: ws
    ws-opts:
      path: "${WSPATH}"
      headers:
        Host: "${VMDOMAIN}"
EOF
    else
      local vmess_json vmess_b64
      vmess_json=$(cat <<EOF
{"v":"2","ps":"${host_tag}-vmess-direct","add":"${NODE_HOST}","port":"${VMPORT}","id":"${UUID}","aid":"0","scy":"auto","net":"ws","type":"none","host":"${NODE_HOST}","path":"${WSPATH}","tls":""}
EOF
)
      vmess_b64=$(printf '%s' "$vmess_json" | base64 | tr -d '\r\n')
      printf 'vmess://%s\n' "$vmess_b64" >> "$LIST_FILE"

      cat >> "$CLASH_FILE" <<EOF
  - name: "${host_tag}-vmess-direct"
    type: vmess
    server: "${NODE_HOST}"
    port: ${VMPORT}
    uuid: "${UUID}"
    alterId: 0
    cipher: auto
    tls: false
    network: ws
    ws-opts:
      path: "${WSPATH}"
      headers:
        Host: "${NODE_HOST}"
EOF
    fi
  fi
}

build_config

if ! "$SB_BIN" check -c "$SB_CONFIG" >/dev/null 2>&1; then
  red "sing-box 配置校验失败，详细报错如下："
  "$SB_BIN" check -c "$SB_CONFIG"
  exit 1
fi

if [ "$KEEP_MODE" != "keep" ]; then
  if [ -x "${SCRIPT_DIR}/killsing-box.sh" ]; then
    "${SCRIPT_DIR}/killsing-box.sh" >/dev/null 2>&1 || true
  else
    pkill -u "$USER" -f "serv00sb" >/dev/null 2>&1 || true
  fi
  sleep 1
fi

if ! pgrep -u "$USER" -f "serv00sb" >/dev/null 2>&1; then
  nohup "$SB_BIN" run -c "$SB_CONFIG" >/dev/null 2>&1 &
  sleep 1
fi

if [ -n "$ARGO_AUTH" ] && [ -x "${SCRIPT_DIR}/cloudflared" ]; then
  if ! pgrep -u "$USER" -f "cloudflared" >/dev/null 2>&1; then
    nohup "${SCRIPT_DIR}/cloudflared" tunnel --edge-ip-version auto --no-autoupdate --protocol http2 run --token "$ARGO_AUTH" >/dev/null 2>&1 &
  fi
fi

export_links

if pgrep -u "$USER" -f "serv00sb" >/dev/null 2>&1; then
  green "serv00sb 启动成功！节点链接已写入：${LIST_FILE}"
  if [ "$KEEP_MODE" != "keep" ]; then
    echo "================ 通用节点链接 (Xray / sing-box / 小火箭 / Nekobox) ================"
    cat "$LIST_FILE"
    echo "==================================================================================="
  fi
else
  red "serv00sb 启动失败，请检查日志：${SB_LOG}"
  tail -n 20 "$SB_LOG" 2>/dev/null || true
  exit 1
fi
