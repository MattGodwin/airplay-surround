#!/usr/bin/env bash
# Stage 0: Configure UFW firewall for SSH, LAN-only Web UI, and AirPlay 2 + NQPTP + mDNS.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

ensure_not_root
load_configs

if ! command -v ufw >/dev/null 2>&1; then
  die "ufw is not installed. Run 10-base-system.sh first."
fi

WEB_PORT="${WEB_PORT:-8080}"

log_section "Configuring UFW Firewall"
sudo ufw default deny incoming
sudo ufw default allow outgoing

# SSH (always allowed first so we never lock ourselves out)
sudo ufw allow 22/tcp comment 'SSH'

# Settings Web UI — LAN private subnets only
for cidr in 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12 fe80::/10 fc00::/7; do
  sudo ufw allow from "$cidr" to any port "$WEB_PORT" proto tcp comment 'AirPlay Surround Web UI (LAN)'
done

# mDNS / Bonjour discovery
sudo ufw allow 5353/udp comment 'mDNS / Avahi'

# NQPTP (Precision Time Protocol timing required for AirPlay 2)
sudo ufw allow 319:320/udp comment 'NQPTP AirPlay 2 clock sync'

# Shairport Sync / AirPlay 2 control, DACP, RTP audio, and negotiated ephemeral ports
sudo ufw allow 3689/tcp comment 'AirPlay DACP'
sudo ufw allow 5000/tcp comment 'AirPlay RTSP'
sudo ufw allow 7000/tcp comment 'AirPlay 2 control'
sudo ufw allow 6000:6009/udp comment 'AirPlay RTP audio'
sudo ufw allow 32768:60999/udp comment 'AirPlay 2 ephemeral UDP'
sudo ufw allow 32768:60999/tcp comment 'AirPlay 2 ephemeral TCP'

sudo ufw --force enable
sudo ufw status verbose
log_ok "UFW firewall configured."
