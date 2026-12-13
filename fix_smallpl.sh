#!/usr/bin/env bash
export PATH="/usr/local/bin:/usr/bin:/bin:$PATH"
set -u

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
SB_DIR="${BASE_DIR}/singbox"
SB_META="${SB_DIR}/singbox.json"

red()    { printf '\033[31m%s\033[0m\n' "$*"; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
cyan()   { printf '\033[36m%s\033[0m\n' "$*"; }

echo "========================================================"
cyan "  serv00-play small.pl 一键修复与配置脚本 (v2.0)"
echo "========================================================"

# 1. 开启二进制执行权限
if command -v devil >/dev/null 2>&1; then
  devil binexec on >/dev/null 2>&1 || true
  green "[1/7] 已确保 devil binexec 开启。"
else
  yellow "[1/7] 未检测到 devil 命令，将跳过面板配置步骤。"
fi

# 2. 修补原项目 start.sh / utils.sh 中对 small.pl 不兼容的 IP 提取逻辑
patch_repo_files() {
  for f in "${BASE_DIR}/start.sh" "${BASE_DIR}/utils.sh"; do
    if [ -f "$f" ]; then
      cp -p "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
      perl -pi -e 's/devil vhost list public \| grep "\$sno" \| awk '\''\{print \$1\}'\''/LC_ALL=C devil vhost list all | grep -Eiv '\''web[0-9]*\\.|cache[0-9]*\\.'\'' | grep -Eo '\''([0-9]{1,3}\\.){3}[0-9]{1,3}'\'' | head -n 1/g' "$f" 2>/dev/null || true
    fi
  done
  chmod +x "${BASE_DIR}/start.sh" "${BASE_DIR}/keepalive.sh" \
           "${SB_DIR}/start.sh" "${SB_DIR}/killsing-box.sh" \
           "${SB_DIR}/serv00sb" 2>/dev/null || true
}
patch_repo_files
green "[2/7] 已完成原项目脚本兼容修补与权限设置。"

# 3. 自动分离 small.pl 的「直连主 IP (Hy2)」与「网页反代 IP (VMess SSL)」
DIRECT_IP=""
WEB_IP=""
if command -v devil >/dev/null 2>&1; then
  VHOST_OUT="$(LC_ALL=C devil vhost list all 2>/dev/null || true)"
  DIRECT_IP=$(printf '%s\n' "$VHOST_OUT" \
    | grep -Eiv 'web[0-9]*\.|cache[0-9]*\.' \
    | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' \
    | grep -Ev '^(127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)' \
    | head -n 1)
  WEB_IP=$(printf '%s\n' "$VHOST_OUT" \
    | grep -Ei 'web[0-9]*\.' \
    | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' \
    | head -n 1)
fi
if [ -z "$DIRECT_IP" ]; then
  DIRECT_IP=$(curl -s4 --max-time 5 icanhazip.com 2>/dev/null | tr -d '[:space:]')
fi
if [ -z "$WEB_IP" ]; then
  WEB_IP="$DIRECT_IP"
fi

echo ""
cyan "[3/7] 检测到 small.pl 网络地址："
echo "  - 直连主 IP (用于 Hysteria2 UDP) : ${DIRECT_IP:-未检测到}"
echo "  - 网页反代 IP (用于 VMess SSL)   : ${WEB_IP:-未检测到}"
read -r -p "确认 Hysteria2 直连主 IP [回车使用 ${DIRECT_IP}]: " INPUT_DIRECT_IP
HY2_IP="${INPUT_DIRECT_IP:-$DIRECT_IP}"
if [ -z "$HY2_IP" ]; then
  red "直连主 IP 不能为空，请先执行 devil vhost list all 或 curl -s4 icanhazip.com 核对。"
  exit 1
fi

# 4. 读取旧配置作为默认值，并核对/放行 TCP(VMess) 与 UDP(Hy2) 端口
OLD_VMPORT=""
OLD_HY2PORT=""
OLD_UUID=""
OLD_WSPATH=""
OLD_VMDOMAIN=""
OLD_HY2DOMAIN=""
if [ -f "$SB_META" ] && command -v jq >/dev/null 2>&1; then
  OLD_VMPORT=$(jq -r '.VMPORT // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_HY2PORT=$(jq -r '.HY2PORT // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_UUID=$(jq -r '.UUID // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_WSPATH=$(jq -r '.WSPATH // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_VMDOMAIN=$(jq -r '.VMDOMAIN // .DOMAIN // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_HY2DOMAIN=$(jq -r '.HY2DOMAIN // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
fi

echo ""
cyan "[4/7] 当前已放行端口列表："
if command -v devil >/dev/null 2>&1; then
  devil port list
fi

DEFAULT_VMPORT="${OLD_VMPORT:-20001}"
DEFAULT_HY2PORT="${OLD_HY2PORT:-20002}"
DEFAULT_UUID="${OLD_UUID:-$(uuidgen | tr 'A-Z' 'a-z')}"
DEFAULT_WSPATH="${OLD_WSPATH:-vmess}"
DEFAULT_WSPATH="${DEFAULT_WSPATH#/}"

read -r -p "请输入 VMess 使用的 TCP 端口 [${DEFAULT_VMPORT}]: " VMPORT
VMPORT="${VMPORT:-$DEFAULT_VMPORT}"

read -r -p "请输入 Hysteria2 使用的 UDP 端口 [${DEFAULT_HY2PORT}]: " HY2PORT
HY2PORT="${HY2PORT:-$DEFAULT_HY2PORT}"

read -r -p "请输入 UUID / Hy2密码 [${DEFAULT_UUID}]: " UUID
UUID="${UUID:-$DEFAULT_UUID}"

read -r -p "请输入 VMess WebSocket 路径 (无需加/) [${DEFAULT_WSPATH}]: " WSPATH
WSPATH="${WSPATH:-$DEFAULT_WSPATH}"
WSPATH="${WSPATH#/}"

if command -v devil >/dev/null 2>&1; then
  PORT_LIST="$(devil port list 2>/dev/null || true)"
  if ! printf '%s\n' "$PORT_LIST" | grep -Eqi "tcp[[:space:]]+${VMPORT}\b|${VMPORT}[[:space:]]+tcp"; then
    yellow "正在放行 TCP 端口 ${VMPORT}..."
    devil port add tcp "$VMPORT" vmess || yellow "TCP 端口放行异常，请检查是否已达端口上限。"
  fi
  if ! printf '%s\n' "$PORT_LIST" | grep -Eqi "udp[[:space:]]+${HY2PORT}\b|${HY2PORT}[[:space:]]+udp"; then
    yellow "正在放行 UDP 端口 ${HY2PORT}..."
    devil port add udp "$HY2PORT" hy2 || yellow "UDP 端口放行异常，请检查是否已达端口上限。"
  fi
fi

# 5. 配置 VMess+WS+TLS 域名反代 + 关闭 PoW + 申请网页 SSL
echo ""
DEFAULT_VMDOMAIN="${OLD_VMDOMAIN:-${USER}.smallhost.pl}"
cyan "[5/7] VMess+WS+TLS 域名反代配置"
read -r -p "是否配置 small.pl 域名反代并关闭 PoW？[Y/n]: " SETUP_PROXY
SETUP_PROXY="${SETUP_PROXY:-Y}"

VMDOMAIN=""
if [[ "$SETUP_PROXY" =~ ^[Yy]$ ]]; then
  read -r -p "请输入用于 VMess 的域名 [${DEFAULT_VMDOMAIN}]: " VMDOMAIN
  VMDOMAIN="${VMDOMAIN:-$DEFAULT_VMDOMAIN}"

  if command -v devil >/dev/null 2>&1; then
    WWW_LIST="$(devil www list 2>/dev/null || true)"
    if printf '%s\n' "$WWW_LIST" | grep -qw "$VMDOMAIN"; then
      if ! printf '%s\n' "$WWW_LIST" | grep -w "$VMDOMAIN" | grep -qi "proxy"; then
        yellow "检测到域名 ${VMDOMAIN} 当前不是 proxy 类型（通常是默认 PHP 站点）。"
        read -r -p "是否删除旧站点并重建为 proxy 指向 localhost:${VMPORT}？[Y/n]: " REBUILD_WWW
        REBUILD_WWW="${REBUILD_WWW:-Y}"
        if [[ "$REBUILD_WWW" =~ ^[Yy]$ ]]; then
          devil www del "$VMDOMAIN" || true
          devil www add "$VMDOMAIN" proxy localhost "$VMPORT"
        fi
      fi
    else
      devil www add "$VMDOMAIN" proxy localhost "$VMPORT"
    fi

    yellow "正在关闭 ${VMDOMAIN} 的 small.pl PoW 防护..."
    devil www options "$VMDOMAIN" pow off || true

    yellow "正在为 ${VMDOMAIN} 申请 Let's Encrypt SSL 证书 (Web IP: ${WEB_IP})..."
    devil ssl www add "$WEB_IP" le le "$VMDOMAIN" || yellow "SSL 证书可能已存在或域名尚未解析到 ${WEB_IP}，可稍后执行 devil ssl www list 检查。"
  fi
fi

# 6. 可选：为 Hysteria2 配置专属域名 + Cloudflare DNS-01 正规 CA 证书 (ec-384)
echo ""
cyan "[6/7] Hysteria2 正规 CA 证书配置（零警告兼容 Xray 26+ 与 sing-box，推荐）"
echo "  提示：需提前在 Cloudflare 添加指向 ${HY2_IP} 的 A 记录，并关闭橙色小云朵（仅 DNS）。"
HY2DOMAIN="$OLD_HY2DOMAIN"
HY2SNI="www.bing.com"

if [ -n "$OLD_HY2DOMAIN" ]; then
  read -r -p "是否使用 Hy2 专属域名 [${OLD_HY2DOMAIN}]？(输入新域名 / 直接回车保留 / 输入 none 改回自签证书): " INPUT_HY2DOM
  if [ "$INPUT_HY2DOM" = "none" ]; then
    HY2DOMAIN=""
  elif [ -n "$INPUT_HY2DOM" ]; then
    HY2DOMAIN="$INPUT_HY2DOM"
  fi
else
  read -r -p "请输入 Hy2 专属域名（如 hy2.example.com，直接回车则使用自签证书+pinSHA256）: " HY2DOMAIN
fi

if [ -n "$HY2DOMAIN" ]; then
  HY2SNI="$HY2DOMAIN"
  read -r -p "是否立即通过 acme.sh (Cloudflare DNS API) 为 ${HY2DOMAIN} 签发/更新 ec-384 证书？[y/N]: " ISSUE_CERT
  if [[ "$ISSUE_CERT" =~ ^[Yy]$ ]]; then
    if [ ! -x "$HOME/.acme.sh/acme.sh" ]; then
      read -r -p "请输入用于注册 acme.sh 的邮箱: " ACME_EMAIL
      curl -s https://get.acme.sh | sh -s email="${ACME_EMAIL:-admin@${HY2DOMAIN}}"
    fi
    read -r -p "请输入 Cloudflare API Token (CF_Token): " CF_TOKEN_IN
    read -r -p "请输入 Cloudflare Zone ID (CF_Zone_ID): " CF_ZONE_IN
    export CF_Token="$CF_TOKEN_IN"
    export CF_Zone_ID="$CF_ZONE_IN"

    "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt
    if "$HOME/.acme.sh/acme.sh" --issue --dns dns_cf -d "$HY2DOMAIN" --keylength ec-384; then
      "$HOME/.acme.sh/acme.sh" --install-cert -d "$HY2DOMAIN" --ecc \
        --fullchain-file "${SB_DIR}/cert.pem" \
        --key-file "${SB_DIR}/private.key" \
        --reloadcmd "PATH=/usr/local/bin:/usr/bin:/bin bash ${SB_DIR}/start.sh"
      green "Let's Encrypt (ec-384) 证书安装成功并已绑定自动重载！"
    else
      yellow "acme.sh 证书签发失败，请检查 CF_Token/CF_Zone_ID 或 DNS 解析，将暂时沿用现有/自签证书。"
    fi
  fi
fi

# 7. 写入 singbox.json 并启动服务 + 端口自检
mkdir -p "$SB_DIR"
jq -n \
  --arg type "3" \
  --argjson vmport "$VMPORT" \
  --arg hy2ip "$HY2_IP" \
  --argjson hy2port "$HY2PORT" \
  --arg uuid "$UUID" \
  --arg hy2pass "$UUID" \
  --arg wspath "$WSPATH" \
  --arg vmdomain "$VMDOMAIN" \
  --arg hy2domain "$HY2DOMAIN" \
  --arg hy2sni "$HY2SNI" \
  '{
    TYPE: $type,
    VMPORT: $vmport,
    HY2IP: $hy2ip,
    HY2PORT: $hy2port,
    UUID: $uuid,
    HY2PASS: $hy2pass,
    WSPATH: $wspath,
    VMDOMAIN: $vmdomain,
    HY2DOMAIN: $hy2domain,
    HY2SNI: $hy2sni,
    ARGO_AUTH: null,
    ARGO_DOMAIN: null
  }' > "$SB_META"

green "[7/7] 已更新 ${SB_META}，正在启动 serv00sb..."
echo ""
bash "${SB_DIR}/start.sh"

echo ""
cyan "================ 端口监听自检 (sockstat) ================"
if command -v sockstat >/dev/null 2>&1; then
  sockstat -4 -l | grep -E "serv00sb|:${VMPORT}|:${HY2PORT}" || yellow "未在 sockstat 中看到监听端口，请查看 ${SB_DIR}/sing-box.log"
else
  pgrep -a -u "$USER" -f "serv00sb" || true
fi

echo ""
cyan "================ Clash / Mihomo 节点配置片段 ================"
cat "${SB_DIR}/clash_proxies.yaml" 2>/dev/null || true
echo "============================================================="
green "全部修复完成！如需查看节点，随时执行：cat ~/serv00-play/singbox/list"
