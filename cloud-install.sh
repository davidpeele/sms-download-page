#!/usr/bin/env bash
#
# Service Management System — cloud VM installer (Oracle Cloud, or any Ubuntu VM).
#
# Installs SMS with Docker (via install.sh), keeps it off the public internet,
# and puts a secure front door in front of it. Pick ONE access mode:
#
#   cloudflare  Your own web address (https://sms.yourcompany.com) through a free
#               Cloudflare Tunnel. Needs a domain on Cloudflare. No open ports.
#               Best for most businesses: field phones just open a web page.
#   tailscale   Private https address (https://sms.<your-tailnet>.ts.net) that only
#               devices signed in to your Tailscale network can open. No domain.
#   zerotier    Private address on your ZeroTier network. No domain.
#
# Usage (as root on the VM):
#   sudo bash cloud-install.sh --mode cloudflare --token <TUNNEL_TOKEN>
#   sudo bash cloud-install.sh --mode tailscale [--authkey <TS_AUTH_KEY>]
#   sudo bash cloud-install.sh --mode zerotier --network <16-char-network-id>
#
# Run with no arguments to be asked questions instead. Re-running is safe: it
# updates SMS to the latest image and leaves your data in /opt/sms/data alone.
# Step-by-step guide: https://davidpeele.github.io/sms-download-page/oracle-cloud-install.html
#
set -euo pipefail

INSTALL_URL="https://davidpeele.github.io/sms-download-page/install.sh"
PORT=8347
APP_DIR="/opt/sms"

MODE="" TOKEN="" AUTHKEY="" ZT_NET=""

say()  { printf '\n\033[1;36m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31mError:\033[0m %s\n\n' "$*" >&2; exit 1; }

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --mode)    MODE="${2:-}"; shift 2 ;;
    --token)   TOKEN="${2:-}"; shift 2 ;;
    --authkey) AUTHKEY="${2:-}"; shift 2 ;;
    --network) ZT_NET="${2:-}"; shift 2 ;;
    -h|--help) usage 0 ;;
    *) printf 'Unknown option: %s\n\n' "$1" >&2; usage 1 ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "Please run as root: sudo bash cloud-install.sh"
command -v apt-get >/dev/null 2>&1 || die "This script expects Ubuntu or Debian (apt). Choose an Ubuntu image for your VM."

case "$(uname -m)" in
  x86_64|amd64)  ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) die "Unsupported CPU architecture: $(uname -m)" ;;
esac

# Interactive prompts when run with no flags (reads from the terminal even when piped).
ask() { local p="$1" v; read -r -p "$p" v </dev/tty || true; printf '%s' "$v"; }
if [ -z "$MODE" ]; then
  printf '\nHow should people reach SMS?\n'
  printf '  1) cloudflare - your own web address (needs a domain on Cloudflare)\n'
  printf '  2) tailscale  - private, only devices on your Tailscale network\n'
  printf '  3) zerotier   - private, only devices on your ZeroTier network\n'
  case "$(ask 'Choose 1, 2 or 3 [1]: ')" in
    2|tailscale) MODE="tailscale" ;;
    3|zerotier)  MODE="zerotier" ;;
    *)           MODE="cloudflare" ;;
  esac
fi
case "$MODE" in
  cloudflare)
    [ -n "$TOKEN" ] || TOKEN="$(ask 'Paste the Cloudflare tunnel token (the long string after --token / "service install"): ')"
    # Accept the whole "cloudflared service install XXXX" line if pasted by mistake.
    TOKEN="${TOKEN##* }"
    [ -n "$TOKEN" ] || die "A tunnel token is required for cloudflare mode. See https://davidpeele.github.io/sms-download-page/oracle-cloud-install.html, step 6." ;;
  tailscale) : ;;
  zerotier)
    [ -n "$ZT_NET" ] || ZT_NET="$(ask 'ZeroTier network ID (16 characters): ')"
    [[ "$ZT_NET" =~ ^[0-9a-fA-F]{16}$ ]] || die "That doesn't look like a ZeroTier network ID (16 hex characters)." ;;
  *) die "Unknown mode '$MODE' (use cloudflare, tailscale or zerotier)." ;;
esac

say "SMS cloud installer — mode: ${MODE}, Linux/${ARCH}"

# ── 1. Base OS: updates, automatic security patches, swap on small VMs ───────
say "Updating the operating system (this can take a few minutes)…"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get upgrade -y -qq
apt-get install -y -qq curl ca-certificates unattended-upgrades >/dev/null
dpkg-reconfigure -f noninteractive unattended-upgrades >/dev/null 2>&1 || true
ok "System updated; automatic security updates on"

MEM_MB="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
if [ "$MEM_MB" -lt 2048 ] && ! swapon --show | grep -q .; then
  say "Small VM (${MEM_MB} MB RAM) — adding a 2 GB swap file so PDFs render reliably…"
  fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
  chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  ok "Swap enabled"
fi

# ── 2. SMS itself (Docker + compose + image) via the standard installer ──────
# Tunnel modes publish SMS on loopback only, so nothing listens publicly.
# ZeroTier traffic arrives on its own network interface, so it needs 0.0.0.0;
# Oracle's default firewall (security list) still blocks port 8347 from the internet.
if [ "$MODE" = "zerotier" ]; then BIND="0.0.0.0"; else BIND="127.0.0.1"; fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo /nonexistent)"
say "Installing SMS…"
if [ -f "${HERE}/install.sh" ]; then
  SMS_BIND="$BIND" bash "${HERE}/install.sh"
else
  curl -fsSL "$INSTALL_URL" -o /tmp/sms-install.sh || die "Could not download ${INSTALL_URL}"
  SMS_BIND="$BIND" bash /tmp/sms-install.sh
  rm -f /tmp/sms-install.sh
fi
grep -q "${BIND}:${PORT}:${PORT}" "${APP_DIR}/docker-compose.yml" \
  || die "The installed compose file does not bind ${BIND}:${PORT}. Your copy of install.sh may be older than this script; get the latest and re-run."
ok "SMS running on ${BIND}:${PORT}"

# ── 3. Front door ────────────────────────────────────────────────────────────
case "$MODE" in
  cloudflare)
    say "Installing Cloudflare Tunnel (cloudflared)…"
    curl -fsSL -o /tmp/cloudflared.deb \
      "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}.deb" \
      || die "Could not download cloudflared."
    dpkg -i /tmp/cloudflared.deb >/dev/null && rm -f /tmp/cloudflared.deb
    if systemctl list-unit-files | grep -q '^cloudflared.service'; then
      # Re-run: replace the token in case it changed.
      cloudflared service uninstall >/dev/null 2>&1 || true
    fi
    cloudflared service install "$TOKEN" >/dev/null 2>&1 || die "cloudflared did not accept the token. Copy it again from the Cloudflare dashboard."
    systemctl enable --now cloudflared >/dev/null 2>&1 || true
    sleep 3
    systemctl is-active --quiet cloudflared && ok "Tunnel connected" || warn "cloudflared is not running yet — check: journalctl -u cloudflared -n 50"
    WHERE="the address you set as the tunnel's Public Hostname (for example https://sms.yourcompany.com)" ;;

  tailscale)
    say "Installing Tailscale…"
    command -v tailscale >/dev/null 2>&1 || curl -fsSL https://tailscale.com/install.sh | sh
    if [ -n "$AUTHKEY" ]; then
      tailscale up --authkey="$AUTHKEY" --hostname=sms
    else
      printf '\nOpen the link Tailscale prints below and sign in to add this server to your network.\n'
      tailscale up --hostname=sms
    fi
    # HTTPS inside your tailnet, proxied to SMS on localhost (needs HTTPS enabled
    # in the Tailscale admin console: DNS → Enable HTTPS).
    tailscale serve --bg "http://127.0.0.1:${PORT}" >/dev/null 2>&1 \
      || warn "tailscale serve failed. In the Tailscale admin console turn on MagicDNS and HTTPS, then run: sudo tailscale serve --bg http://127.0.0.1:${PORT}"
    TS_NAME="$(tailscale status --json 2>/dev/null | sed -n 's/.*"DNSName": *"\([^"]*\)\.".*/\1/p' | head -1)"
    ok "Tailscale up"
    WHERE="https://${TS_NAME:-sms.<your-tailnet>.ts.net} (from any device signed in to your Tailscale network)" ;;

  zerotier)
    say "Installing ZeroTier…"
    command -v zerotier-cli >/dev/null 2>&1 || curl -fsSL https://install.zerotier.com | bash
    zerotier-cli join "$ZT_NET" >/dev/null
    ok "Asked to join network ${ZT_NET}"
    warn "Approve this server in my.zerotier.com → your network → Members (tick 'Auth')."
    for _ in $(seq 1 60); do
      ZT_IP="$(ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^zt/ {sub(/\/.*/,"",$4); print $4; exit}')"
      [ -n "$ZT_IP" ] && break; sleep 5
    done
    WHERE="http://${ZT_IP:-<ZeroTier IP of this server>}:${PORT} (from devices on your ZeroTier network)" ;;
esac

printf '\n\033[1;32m────────────────────────────────────────────────────────\033[0m\n'
cat <<EOF
 SMS is installed on this cloud server.

   Open it at: ${WHERE}

   First visit: enter your license key, then create your admin account.

 Good to know:
   SMS data + backups:  ${APP_DIR}/data
   Update SMS:          Admin → Updates in the app, or re-run this script
   Logs:                docker logs -f sms_app
EOF
printf '\033[1;32m────────────────────────────────────────────────────────\033[0m\n\n'
