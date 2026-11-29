#!/usr/bin/env bash
set -Eeuo pipefail

# 在 VPS(出口节点)上给已运行的 mihomo 增加 Hysteria2 入站(UDP),并开启 BBR。
# 前提: Ubuntu + systemd 服务 mihomo,配置在 /etc/mihomo/config.yaml 且已有 listeners:
#       (即 install-mihomo-tailscale.sh 装好的环境),
#       服务以 mihomo 用户运行(绑定 443 需要 AmbientCapabilities=CAP_NET_BIND_SERVICE)。
# 用法: sudo bash add-hysteria2.sh [端口,默认 443] [客户端节点名,默认 <主机名>-hy2]
# 现有的 socks / reality 等入站不动;改之前备份配置,校验或启动失败自动还原。
# 完成后打印客户端节点;云厂商控制台的防火墙 / 安全组需要手动放行 UDP 端口。
# Hysteria2 走 QUIC,拥塞控制不因丢包降速,适合丢包高、晚高峰拥堵的线路(TCP 的 reality 会被拖得很慢)。

readonly CONFIG_DIR="/etc/mihomo"
readonly CONFIG_PATH="${CONFIG_DIR}/config.yaml"
readonly MIHOMO="/usr/local/bin/mihomo"
readonly PORT="${1:-443}"
readonly NODE_NAME="${2:-$(hostname -s)-hy2}"
readonly SNI="www.bing.com"
readonly CRT="${CONFIG_DIR}/hy2.crt"
readonly KEY="${CONFIG_DIR}/hy2.key"

fail() { printf '错误:%s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || fail "请用 sudo 运行:sudo bash $0"
[[ -f "${CONFIG_PATH}" ]] || fail "未找到 ${CONFIG_PATH}"
[[ -x "${MIHOMO}" ]] || fail "未找到 ${MIHOMO}"
grep -q '^listeners:' "${CONFIG_PATH}" || fail "${CONFIG_PATH} 里没有 listeners:"
grep -Eq '^\s*type:\s*hysteria2' "${CONFIG_PATH}" && fail "已经有 hysteria2 入站了,不重复添加"
if ss -Hlun "sport = :${PORT}" | grep -q .; then fail "UDP ${PORT} 已被占用"; fi
command -v openssl >/dev/null || { apt-get update && apt-get install -y openssl; }

backup="${CONFIG_PATH}.bak.$(date +%Y%m%d%H%M%S)"
cp -a "${CONFIG_PATH}" "${backup}"
printf '已备份配置:%s\n' "${backup}"

# 自签证书(客户端用 fingerprint 固定证书,不需要域名)
if [[ ! -f "${CRT}" ]]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -subj "/CN=${SNI}" -keyout "${KEY}" -out "${CRT}" 2>/dev/null
fi
chown root:mihomo "${CRT}" "${KEY}"; chmod 0640 "${CRT}" "${KEY}"

password="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"

block="$(cat <<EOF
  - name: hy2-in
    type: hysteria2
    listen: 0.0.0.0
    port: ${PORT}
    users:
      user1: ${password}
    certificate: ${CRT}
    private-key: ${KEY}
    alpn: [h3]
    masquerade: https://${SNI}
    proxy: DIRECT
EOF
)"
tmp="$(mktemp)"
BLK="${block}" awk '{ print } /^listeners:/ { print ENVIRON["BLK"] }' "${CONFIG_PATH}" >"${tmp}"
cat "${tmp}" >"${CONFIG_PATH}"; rm -f "${tmp}"

if ! "${MIHOMO}" -t -d "${CONFIG_DIR}"; then
  cp -a "${backup}" "${CONFIG_PATH}"
  fail "配置校验失败,已还原"
fi

# BBR
if [[ "$(sysctl -n net.ipv4.tcp_congestion_control)" != bbr ]]; then
  printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' >/etc/sysctl.d/99-bbr.conf
  sysctl -q -p /etc/sysctl.d/99-bbr.conf || true
fi
# QUIC 用的 UDP 缓冲区
printf 'net.core.rmem_max=16777216\nnet.core.wmem_max=16777216\n' >/etc/sysctl.d/99-udp-buffer.conf
sysctl -q -p /etc/sysctl.d/99-udp-buffer.conf || true

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow "${PORT}/udp" >/dev/null
fi

systemctl restart mihomo
sleep 2
if ! ss -Hlun "sport = :${PORT}" | grep -q .; then
  journalctl -u mihomo -n 20 --no-pager || true
  cp -a "${backup}" "${CONFIG_PATH}"; systemctl restart mihomo
  fail "mihomo 没有监听 UDP ${PORT}(上面是日志),已还原配置。若提示 permission denied,需要给服务加 AmbientCapabilities=CAP_NET_BIND_SERVICE"
fi

fp="$(openssl x509 -in "${CRT}" -noout -fingerprint -sha256 | cut -d= -f2)"
ip="$(curl -s --max-time 5 https://api.ipify.org || echo '<VPS 公网 IP>')"

printf '\n完成。拥塞控制:%s\n' "$(sysctl -n net.ipv4.tcp_congestion_control)"
printf '记得在云厂商控制台的防火墙 / 安全组放行 UDP %s,否则客户端连接超时。\n\n' "${PORT}"
cat <<EOF
客户端节点(加进 mihomo / Clash Verge 的 proxies):
  - name: ${NODE_NAME}
    type: hysteria2
    server: ${ip}
    port: ${PORT}
    password: "${password}"
    sni: ${SNI}
    fingerprint: "${fp}"
    alpn: [h3]
    up: "20 Mbps"     # 填本机实际上行带宽
    down: "100 Mbps"  # 填本机实际下行带宽
EOF
