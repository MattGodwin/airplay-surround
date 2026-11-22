#!/usr/bin/env bash
# Safe manual system update script (since automatic unattended upgrades are disabled).
# Updates APT packages, restarts user audio services if needed, and runs selftest.sh.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

ensure_not_root

log_section "Updating Raspberry Pi OS Packages"
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update
sudo apt-get upgrade -y
sudo apt-get autoremove -y

log_section "Verifying Audio & Services"
"${REPO_DIR}/scripts/apply-audio.sh" --apply-live || true
"${REPO_DIR}/selftest.sh"

if [[ -f /var/run/reboot-required ]]; then
  log_warn "A reboot is required to complete kernel/system updates. Run 'sudo reboot' when convenient."
fi
