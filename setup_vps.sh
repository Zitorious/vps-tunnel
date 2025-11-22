#!/usr/bin/env bash
#=====================================================================
#  Lightweight Ubuntu VPS tunnel installer
#  • NextDNS (DNS‑over‑TLS/DoH)
#  • Xray‑core 2 (VLESS + Reality)
#  • Optional NordVPN (client or manual OpenVPN/WireGuard)
#  • Optional Private Internet Access (PIA) via OpenVPN
#=====================================================================

set -euo pipefail
IFS=$'\n\t'

# --------------------------------------------------------------
#  Helper functions
# --------------------------------------------------------------
log() { echo -e "\e[32m[+] $*\e[0m"; }
err() { echo -e "\e[31m[-] $*\e[0m" >&2; exit 1; }

# --------------------------------------------------------------
#  Parse arguments
# --------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)       DOMAIN="$2"; shift 2 ;;
    --nextdns)      NEXTDNS_ID="$2"; shift 2 ;;
    --port)         XRR_PORT="$2"; shift 2 ;;
    --bind)         XRR_BIND="$2"; shift 2 ;;
    --uuid)         XRR_UUID="$2"; shift 2 ;;
    --nordvpn)      ENABLE_NORDVPN="yes"; shift ;;
    --nordvpn-user) NORD_USER="$2"; shift 2 ;;
    --nordvpn-pass) NORD_PASS="$2"; shift 2 ;;
    --nordvpn-manual) NORD_MANUAL_B64="$2"; shift 2 ;;
    --pia)          ENABLE_PIA="yes"; shift ;;
    --pia-manual)   PIA_MANUAL_B64="$2"; shift 2 ;;
    *) err "Unknown option: $1";;
  esac
done

# --------------------------------------------------------------
#  Validate mandatory arguments
# --------------------------------------------------------------
[[ -n "${DOMAIN:-}" ]]      || err "--domain is required"
[[ -n "${NEXTDNS_ID:-}" ]]  || err "--nextdns is required"
XRR_PORT=${XRR_PORT:-443}
XRR_BIND=${XRR_BIND:-0.0.0.0}
XRR_UUID=${XRR_UUID:-$(cat /proc/sys/kernel/random/uuid)}

# --------------------------------------------------------------
#  1️⃣  System update & prerequisites
# --------------------------------------------------------------
log "Updating system & installing prerequisites…"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq
apt-get install -y -qq curl wget gnupg lsb-release software-properties-common \
    unzip jq ufw socat

# --------------------------------------------------------------
#  2️⃣  Firewall (allow SSH + Xray port)
# --------------------------------------------------------------
log "Configuring UFW…"
ufw allow OpenSSH
ufw allow "${XRR_PORT}/tcp"
ufw --force enable

# --------------------------------------------------------------
#  3️⃣  Install NextDNS (systemd service)
# --------------------------------------------------------------
log "Installing NextDNS…"
bash -c "$(curl -fsSL https://nextdns.io/install)" -a -b /usr/local/bin
cat > /etc/nextdns.conf <<EOF
config ${NEXTDNS_ID}
EOF
chmod 600 /etc/nextdns.conf

cat > /etc/systemd/system/nextdns.service <<'EOS'
[Unit]
Description=NextDNS DNS‑over‑TLS/DoH client
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/nextdns run -config /etc/nextdns.conf
Restart=on-failure
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOS

systemctl daemon-reload
systemctl enable --now nextdns.service

# --------------------------------------------------------------
#  4️⃣  Install Xray‑core (latest release)
# --------------------------------------------------------------
log "Installing Xray‑core…"
XVER=$(curl -s https://api.github.com/repos/XTLS/Xray-core/releases/latest | jq -r .tag_name)
XURL="https://github.com/XTLS/Xray-core/releases/download/${XVER}/Xray-linux-64.zip"
wget -qO /tmp/xray.zip "$XURL"
unzip -q /tmp/xray.zip -d /usr/local/bin
chmod +x /usr/local/bin/xray

# dedicated, unprivileged user
id -u xray &>/dev/null || useradd -r -s /usr/sbin/nologin xray

# --------------------------------------------------------------
#  5️⃣  TLS certificate (Let’s Encrypt) for Reality
# --------------------------------------------------------------
log "Obtaining Let’s Encrypt cert for ${DOMAIN}…"
apt-get install -y -qq certbot
certbot certonly --standalone --agree-tos --no-eff-email \
    -m "root@${DOMAIN}" -d "${DOMAIN}" --quiet

CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"
[[ -f "${CERT_DIR}/fullchain.pem" ]] || err "TLS cert not found."

# --------------------------------------------------------------
#  6️⃣  Generate Reality keys (publicKey + shortId)
# --------------------------------------------------------------
log "Generating Reality keys…"
REALITY_PRIV=$(openssl genpkey -algorithm X25519 -outform PEM -out /tmp/real_priv.pem 2>/dev/null)
REALITY_PUB=$(openssl pkey -in /tmp/real_priv.pem -pubout -outform PEM -out /tmp/real_pub.pem 2>/dev/null)
REALITY_PUB_B64=$(openssl pkey -pubin -in /tmp/real_pub.pem -outform DER | base64 -w0)
REALITY_SHORTID=$(cat /proc/sys/kernel/random/uuid | cut -c1-8)

log "Reality publicKey: ${REALITY_PUB_B64}"
log "Reality shortId  : ${REALITY_SHORTID}"

# --------------------------------------------------------------
#  7️⃣  Xray configuration (VLESS + Reality)
# --------------------------------------------------------------
XCONF="/etc/xray/config.json"
cat > "$XCONF" <<EOF
{
  "log": {
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log",
    "loglevel": "warning"
  },

  "inbounds": [
    {
      "port": ${XRR_PORT},
      "listen": "${XRR_BIND}",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${XRR_UUID}",
            "flow": "xtls-rprx-vision",
            "level": 0,
            "email": "phone@${DOMAIN}"
          }
        ],
        "decryption": "none",
        "fallbacks": [
          { "dest": 80, "xver": 0 }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "www.google.com:443",
          "xver": 0,
          "serverNames": ["${DOMAIN}"],
          "privateKey": "$(cat /tmp/real_priv.pem | base64 -w0)",
          "shortId": "${REALITY_SHORTID}",
          "publicKey": "${REALITY_PUB_B64}"
        }
      }
    }
  ],

  "outbounds": [
    { "protocol": "freedom", "tag": "direct", "settings": {} },
    { "protocol": "dns",     "tag": "dns-out", "settings": {} }
  ],

  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      { "type": "field", "outboundTag": "direct", "network": "tcp,udp" }
    ]
  },

  "dns": {
    "servers": [
      "https+local://dns.nextdns.io/${NEXTDNS_ID}"
    ]
  }
}
EOF

chmod 600 "$XCONF"
chown xray:xray "$XCONF"

# --------------------------------------------------------------
#  8️⃣  Xray systemd service
# --------------------------------------------------------------
cat > /etc/systemd/system/xray.service <<'EOS'
[Unit]
Description=Xray Proxy Service
After=network.target

[Service]
User=xray
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/xray run -c /etc/xray/config.json
Restart=on-failure
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOS

systemctl daemon-reload
systemctl enable --now xray.service

# --------------------------------------------------------------
#  9️⃣  Optional NordVPN (client or manual OpenVPN/WG)
# --------------------------------------------------------------
if [[ "${ENABLE_NORDVPN:-no}" == "yes" ]]; then
    if [[ -n "${NORD_USER:-}" && -n "${NORD_PASS:-}" ]]; then
        log "Installing official NordVPN client…"
        curl -sSf https://repo.nordvpn.com/gpg/nordvpn_public.asc | apt-key add -
        echo "deb https://repo.nordvpn.com/deb/nordvpn/debian stable main" \
            > /etc/apt/sources.list.d/nordvpn.list
        apt-get update -qq
        apt-get install -y -qq nordvpn
        nordvpn login --username "${NORD_USER}" --password "${NORD_PASS}"
        nordvpn set autoconnect on
        nordvpn set killswitch on
        nordvpn connect
        log "NordVPN client is running."
    elif [[ -n "${NORD_MANUAL_B64:-}" ]]; then
        log "Installing OpenVPN for manual NordVPN config…"
        apt-get install -y -qq openvpn
        mkdir -p /etc/openvpn/nord
        echo "${NORD_MANUAL_B64}" | base64 -d > /etc/openvpn/nord/nordvpn.conf
        systemctl enable --now openvpn-client@north.service
        log "OpenVPN (NordVPN manual) started."
    else
        err "ENABLE_NORDVPN is yes but no credentials or manual config provided."
    fi
fi

# --------------------------------------------------------------
#  🔟  Optional Private Internet Access (PIA) via OpenVPN
# --------------------------------------------------------------
if [[ "${ENABLE_PIA:-no}" == "yes" ]]; then
    log "Installing OpenVPN (required for PIA)…"
    apt-get install -y -qq openvpn
    log "Deploying PIA OpenVPN configuration…"
    echo "${PIA_MANUAL_B64}" | base64 -d > /etc/openvpn/pia.conf
    chmod 600 /etc/openvpn/pia.conf
    systemctl enable --now openvpn-client@pia.service
    log "PIA OpenVPN service status:"
    systemctl status openvpn-client@pia.service | head -n 20
fi

# --------------------------------------------------------------
#  1️⃣1️⃣  Log the VLESS link for the user
# --------------------------------------------------------------
VLESS_LINK="vless://${XRR_UUID}@${DOMAIN}:${XRR_PORT}?encryption=none&security=reality&flow=xtls-rprx-vision&pbk=${REALITY_PUB_B64}&sid=${REALITY_SHORTID}#Phone-Tunnel"

log "================================================================"
log "✅  VLESS‑Reality link (copy‑paste into any VLESS client):"
echo -e "\e[34m${VLESS_LINK}\e[0m"
log "================================================================"

# Save the link to a file for the outer installer to read
echo "${VLESS_LINK}" > /root/setup_vps.log

log "Setup complete. Enjoy your private tunnel! 🚀"
exit 0
