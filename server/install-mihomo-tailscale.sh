#!/usr/bin/env bash
set -Eeuo pipefail

# Install Mihomo as a Tailscale-only SOCKS5 egress proxy on Ubuntu.
# Run as root: sudo bash install-mihomo-tailscale.sh

readonly RELEASE_API="https://api.github.com/repos/MetaCubeX/mihomo/releases/latest"
readonly INSTALL_PATH="/usr/local/bin/mihomo"
readonly CONFIG_DIR="/etc/mihomo"
readonly CONFIG_PATH="${CONFIG_DIR}/config.yaml"
readonly SERVICE_PATH="/etc/systemd/system/mihomo.service"
readonly PROXY_PORT="7891"

fail() {
  printf '错误：%s\n' "$*" >&2
  exit 1
}

[[ "${EUID}" -eq 0 ]] || fail "请用 sudo 运行：sudo bash $0"

if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || fail "此脚本面向 Ubuntu，检测到：${PRETTY_NAME:-未知系统}"
else
  fail "无法识别操作系统"
fi

command -v systemctl >/dev/null || fail "未找到 systemd/systemctl"
command -v tailscale >/dev/null || fail "未找到 tailscale。请先安装并登录 Tailscale。"

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gzip jq

tailscale_ip="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
[[ "${tailscale_ip}" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}$ ]] \
  || fail "没有获取到有效的 Tailscale IPv4。请确认 Tailscale 已登录并在线。"

case "$(dpkg --print-architecture)" in
  amd64) asset_pattern='^mihomo-linux-amd64-v1-v[0-9].*\.gz$' ;;
  arm64) asset_pattern='^mihomo-linux-arm64-v[0-9].*\.gz$' ;;
  *) fail "暂不支持此 CPU 架构：$(dpkg --print-architecture)" ;;
esac

printf '检测到 Tailscale IP：%s\n' "${tailscale_ip}"
printf '正在查询 Mihomo 官方最新稳定版……\n'
release_json="$(curl --fail --silent --show-error --location "${RELEASE_API}")"
download_url="$(jq -r --arg pattern "${asset_pattern}" \
  '[.assets[] | select(.name | test($pattern))][0].browser_download_url // empty' \
  <<<"${release_json}")"
[[ -n "${download_url}" ]] || fail "官方 Release 中没有找到适用于此架构的 Mihomo 文件"

tmp_gz="$(mktemp)"
tmp_bin="$(mktemp)"
cleanup() { rm -f "${tmp_gz}" "${tmp_bin}"; }
trap cleanup EXIT

printf '正在下载 Mihomo……\n'
curl --fail --silent --show-error --location "${download_url}" --output "${tmp_gz}"
gzip -t "${tmp_gz}" || fail "下载文件校验失败"
gzip -dc "${tmp_gz}" >"${tmp_bin}"
chmod 755 "${tmp_bin}"
"${tmp_bin}" -v >/dev/null || fail "下载的 Mihomo 程序无法运行"

if [[ -e "${INSTALL_PATH}" ]]; then
  backup_path="${INSTALL_PATH}.backup.$(date +%Y%m%d%H%M%S)"
  cp -a "${INSTALL_PATH}" "${backup_path}"
  printf '已备份旧程序：%s\n' "${backup_path}"
fi
install -o root -g root -m 0755 "${tmp_bin}" "${INSTALL_PATH}"

if ! getent group mihomo >/dev/null; then
  groupadd --system mihomo
fi
if ! id mihomo >/dev/null 2>&1; then
  useradd --system --gid mihomo --home-dir /nonexistent \
    --shell /usr/sbin/nologin mihomo
fi

install -d -o root -g mihomo -m 0750 "${CONFIG_DIR}"

if [[ ! -e "${CONFIG_PATH}" ]]; then
  read -r -p "代理用户名 [clash]：" proxy_user
  proxy_user="${proxy_user:-clash}"
  [[ "${proxy_user}" =~ ^[A-Za-z0-9._-]+$ ]] || fail "用户名仅允许字母、数字、点、下划线和连字符"

  read -r -s -p "代理密码（留空则自动生成）：" proxy_password
  printf '\n'
  if [[ -z "${proxy_password}" ]]; then
    proxy_password="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
    generated_password=true
  else
    generated_password=false
    [[ "${proxy_password}" =~ ^[A-Za-z0-9._-]{12,}$ ]] \
      || fail "密码至少 12 位，且仅允许字母、数字、点、下划线和连字符"
  fi

  cat >"${CONFIG_PATH}" <<EOF
mode: rule
log-level: info
ipv6: false

listeners:
  - name: tailscale-socks
    type: socks
    listen: ${tailscale_ip}
    port: ${PROXY_PORT}
    udp: true
    users:
      - username: ${proxy_user}
        password: ${proxy_password}
    proxy: DIRECT

rules:
  - MATCH,DIRECT
EOF
  chmod 0640 "${CONFIG_PATH}"
  chown root:mihomo "${CONFIG_PATH}"
else
  printf '发现已有配置，保留不覆盖：%s\n' "${CONFIG_PATH}"
  chown root:mihomo "${CONFIG_PATH}"
  chmod 0640 "${CONFIG_PATH}"
  generated_password=false
fi

"${INSTALL_PATH}" -t -d "${CONFIG_DIR}" || fail "Mihomo 配置检查失败；请检查 ${CONFIG_PATH}"

cat >"${SERVICE_PATH}" <<EOF
[Unit]
Description=Mihomo Tailscale SOCKS5 Proxy
Wants=network-online.target tailscaled.service
After=network-online.target tailscaled.service

[Service]
Type=simple
User=mihomo
Group=mihomo
ExecStartPre=/bin/sh -c 'until ip -4 addr show dev tailscale0 | grep -Fq "inet ${tailscale_ip}/"; do sleep 1; done'
ExecStart=${INSTALL_PATH} -d ${CONFIG_DIR}
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "${SERVICE_PATH}"

systemctl daemon-reload
systemctl enable --now mihomo

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow in on tailscale0 to any port "${PROXY_PORT}" proto tcp >/dev/null
  ufw allow in on tailscale0 to any port "${PROXY_PORT}" proto udp >/dev/null
fi

printf '\nMihomo 服务状态：\n'
systemctl --no-pager --full status mihomo || true

printf '\n安装完成。\n'
printf '服务器 Tailscale IP：%s\n' "${tailscale_ip}"
printf 'SOCKS5 端口：%s（TCP/UDP）\n' "${PROXY_PORT}"
if [[ "${generated_password:-false}" == true ]]; then
  printf '用户名：%s\n密码：%s\n' "${proxy_user}" "${proxy_password}"
else
  printf '用户名和密码：请查看你输入的值或现有配置文件 %s\n' "${CONFIG_PATH}"
fi
printf '\n查看日志：sudo journalctl -u mihomo -f\n'
