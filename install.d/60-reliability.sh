#!/usr/bin/env bash
# Stage 6: Reliability hardening — disable automatic unattended upgrades, cap journal size,
# and verify all boot services are enabled.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

ensure_not_root

log_section "Disabling Automatic APT Upgrades (Use ./update.sh Manually)"
for svc in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
  if systemctl list-unit-files "$svc" >/dev/null 2>&1; then
    sudo systemctl disable --now "$svc" 2>/dev/null || true
    log_info "Disabled ${svc}"
  fi
done

AUTO_CONF="/etc/apt/apt.conf.d/20auto-upgrades"
if sudo test -f "$AUTO_CONF"; then
  backup_file "$AUTO_CONF" 1
fi
sudo tee "$AUTO_CONF" >/dev/null <<'EOF'
// Managed by airplay-surround: prevent surprise mid-film package updates.
// Run ~/airplay-surround/update.sh manually instead.
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
EOF

log_section "Capping Systemd Journal Disk Usage"
sudo mkdir -p /etc/systemd/journald.conf.d
sudo tee /etc/systemd/journald.conf.d/50-airplay-surround.conf >/dev/null <<'EOF'
[Journal]
SystemMaxUse=100M
RuntimeMaxUse=50M
EOF
sudo systemctl restart systemd-journald || true

log_section "Verifying Boot-Enabled Services"
sudo systemctl enable bluetooth.service avahi-daemon.service nqptp.service
systemctl --user enable \
  pipewire.service \
  pipewire-pulse.service \
  wireplumber.service \
  filter-chain.service \
  airplay-surround-bt-reconnect.timer \
  airplay-surround-audio-apply.service \
  airplay-surround-shairport.service \
  airplay-surround-web.service

log_ok "Stage 6 reliability hardening applied."
