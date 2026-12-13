#!/usr/bin/env bash
set -u

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
SB_DIR="${BASE_DIR}/singbox"
SB_META="${SB_DIR}/singbox.json"

red()    { printf '\033[31m%s\033[0m\n' "$*"; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
cyan()   { printf '\033[36m%s\033[0m\n' "$*"; }

echo "========================================================"
cyan "  serv00-play small.pl 一键傻瓜修复与配置脚本"
echo "========================================================"

# 1. 开启二进制执行权限
if command -v devil >/dev/null 2>&1; then
  devil binexec on >/dev/null 2>&1 || true
  green "[1/6] 已确保 devil binexec 开启。"
else
  yellow "[1/6] 未检测到 devil 命令，将跳过面板配置步骤。"
fi

# 2. 自动修补原项目 start.sh / utils.sh 中对 small.pl 不兼容的 IP 获取逻辑
patch_repo_files() {
  for f in "${BASE_DIR}/start.sh" "${BASE_DIR}/utils.sh"; do
    if [ -f "$f" ]; then
      cp -p "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
      # 将依赖 serv00 节点号 ($sno) 的 vhost 查询替换为通用 IPv4 提取
      perl -pi -e 's/devil vhost list public \| grep "\$sno" \| awk '\''\{print \$1\}'\''/LC_ALL=C devil vhost list all | grep -Eo '\''([0-9]{1,3}\\.){3}[0-9]{1,3}'\'' | grep -Ev '\''^(127\\.|10\\.|192\\.168\\.)'\'' | head -n 1/g' "$f" 2>/dev/null || true
    fi
  done
  chmod +x "${BASE_DIR}/start.sh" "${BASE_DIR}/keepalive.sh" \
           "${SB_DIR}/start.sh" "${SB_DIR}/killsing-box.sh" \
           "${SB_DIR}/serv00sb" 2>/dev/null || true
}
patch_repo_files
green "[2/6] 已完成原项目脚本兼容修补与权限设置。"

# 3. 获取真实 small.pl 入站 IP
REAL_IP=""
if command -v devil >/dev/null 2>&1; then
  REAL_IP=$(LC_ALL=C devil vhost list all 2>/dev/null \
    | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' \
    | grep -Ev '^(127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)' \
    | head -n 1)
fi
if [ -z "$REAL_IP" ]; then
  REAL_IP=$(curl -s4 --max-time 5 icanhazip.com 2>/dev/null | tr -d '[:space:]')
fi

cyan "[3/6] 检测到本机入站 IP：${REAL_IP:-未自动检测到}"
read -r -p "确认入站 IP [直接回车使用 ${REAL_IP}]: " INPUT_IP
HY2_IP="${INPUT_IP:-$REAL_IP}"
if [ -z "$HY2_IP" ]; then
  red "入站 IP 不能为空，请先执行 devil vhost list all 查看。"
  exit 1
fi

# 4. 读取旧配置作为默认值，并校验/放行 TCP(VMess) 与 UDP(Hy2) 端口
OLD_VMPORT=""
OLD_HY2PORT=""
OLD_UUID=""
OLD_WSPATH=""
OLD_VMDOMAIN=""
if [ -f "$SB_META" ] && command -v jq >/dev/null 2>&1; then
  OLD_VMPORT=$(jq -r '.VMPORT // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_HY2PORT=$(jq -r '.HY2PORT // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_UUID=$(jq -r '.UUID // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_WSPATH=$(jq -r '.WSPATH // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
  OLD_VMDOMAIN=$(jq -r '.VMDOMAIN // .DOMAIN // empty' "$SB_META" 2>/dev/null | sed 's/^null$//')
fi

echo ""
cyan "[4/6] 当前已放行端口列表："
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

# 自动放行缺失端口
if command -v devil >/dev/null 2>&1; then
  PORT_LIST="$(devil port list 2>/dev/null || true)"
  if ! printf '%s\n' "$PORT_LIST" | grep -Eqi "tcp[[:space:]]+${VMPORT}\b|${VMPORT}[[:space:]]+tcp"; then
    yellow "正在放行 TCP 端口 ${VMPORT}..."
    devil port add tcp "$VMPORT" vmess || yellow "TCP 端口放行提示异常，请检查是否已达端口上限。"
  fi
  if ! printf '%s\n' "$PORT_LIST" | grep -Eqi "udp[[:space:]]+${HY2PORT}\b|${HY2PORT}[[:space:]]+udp"; then
    yellow "正在放行 UDP 端口 ${HY2PORT}..."
    devil port add udp "$HY2PORT" hy2 || yellow "UDP 端口放行提示异常，请检查是否已达端口上限。"
  fi
fi

# 5. 配置 small.pl 域名反代 + 关闭 PoW 防护 + 申请 SSL（供 VMess+WS+TLS 使用）
echo ""
DEFAULT_DOMAIN="${OLD_VMDOMAIN:-${USER}.smallhost.pl}"
cyan "[5/6] VMess+WS+TLS 域名反代配置（推荐，可防运营商阻断并兼容所有客户端）"
read -r -p "是否配置 small.pl 域名反代并关闭 PoW？[Y/n]: " SETUP_PROXY
SETUP_PROXY="${SETUP_PROXY:-Y}"

VMDOMAIN=""
if [[ "$SETUP_PROXY" =~ ^[Yy]$ ]]; then
  read -r -p "请输入用于 VMess 的域名 [${DEFAULT_DOMAIN}]: " VMDOMAIN
  VMDOMAIN="${VMDOMAIN:-$DEFAULT_DOMAIN}"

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

    yellow "正在为 ${VMDOMAIN} 申请 Let's Encrypt SSL 证书..."
    devil ssl www add "$HY2_IP" le le "$VMDOMAIN" || yellow "SSL 证书可能已存在或域名尚未解析到 ${HY2_IP}，稍后可手动执行 devil ssl www list 检查。"
  fi
fi

# 6. 写入 singbox.json 并启动服务 + 端口自检
mkdir -p "$SB_DIR"
cat > "$SB_META" <<EOF
{
  "TYPE": "3",
  "VMPORT": ${VMPORT},
  "HY2IP": "${HY2_IP}",
  "HY2PORT": ${HY2PORT},
  "UUID": "${UUID}",
  "HY2PASS": "${UUID}",
  "WSPATH": "${WSPATH}",
  "VMDOMAIN": "${VMDOMAIN}",
  "HY2SNI": "www.bing.com",
  "ARGO_AUTH": null,
  "ARGO_DOMAIN": null
}
EOF

green "[6/6] 已更新 ${SB_META}，正在启动 serv00sb..."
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
