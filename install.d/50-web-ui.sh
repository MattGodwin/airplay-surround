#!/usr/bin/env bash
# Stage 5: Install and enable the phone-friendly settings web UI as a systemd user service.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

ensure_not_root
load_configs

log_section "Configuring Settings Web UI"
# Auto-generate session secret in config/web.local if empty
if [[ -z "${WEB_SESSION_SECRET:-}" ]]; then
  NEW_SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  python3 - "${CONFIG_DIR}/web.local" "$NEW_SECRET" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
sec = sys.argv[2]
txt = p.read_text(encoding="utf-8")
if re.search(r'^WEB_SESSION_SECRET=', txt, re.M):
    txt = re.sub(r'^WEB_SESSION_SECRET=.*$', f'WEB_SESSION_SECRET="{sec}"', txt, flags=re.M)
else:
    txt += f'\nWEB_SESSION_SECRET="{sec}"\n'
p.write_text(txt, encoding="utf-8")
PY
  chmod 600 "${CONFIG_DIR}/web.local"
  log_info "Generated WEB_SESSION_SECRET in config/web.local"
fi

mkdir -p "${HOME}/.config/systemd/user"
sed "s|@REPO_DIR@|${REPO_DIR}|g" \
  "${REPO_DIR}/systemd/user/airplay-surround-web.service" \
  > "${HOME}/.config/systemd/user/airplay-surround-web.service"

systemctl --user daemon-reload
systemctl --user enable --now airplay-surround-web.service

log_ok "Stage 5 Settings Web UI running on port ${WEB_PORT:-8080}."
