#!/usr/bin/env bash
# Master idempotent installer for airplay-surround on Raspberry Pi 5 (Raspberry Pi OS Lite 64-bit).
#
# Usage:
#   ./install.sh                  # Run all install.d/NN-*.sh stages in order
#   ./install.sh 10 15            # Run only scripts matching the given numeric prefixes
#   ./install.sh --from 20        # Run from prefix 20 onwards
#   ./install.sh --dry-run        # Print which scripts would run

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

DRY_RUN=0
FROM_PREFIX=""
SELECTED=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --from)
      FROM_PREFIX="${2:?--from requires a numeric prefix (e.g. 20)}"
      shift 2
      ;;
    -h|--help)
      sed -n '2,9p' "$0"
      exit 0
      ;;
    *)
      SELECTED+=("$1")
      shift
      ;;
  esac
done

ensure_not_root
ensure_local_configs

mapfile -t SCRIPTS < <(find "${REPO_DIR}/install.d" -maxdepth 1 -type f -name '[0-9][0-9]-*.sh' ! -name '00-*.sh' | sort)

if [[ ${#SCRIPTS[@]} -eq 0 ]]; then
  die "No install scripts found in ${REPO_DIR}/install.d"
fi

for script in "${SCRIPTS[@]}"; do
  base="$(basename "$script")"
  prefix="${base%%-*}"

  if [[ -n "$FROM_PREFIX" && $((10#$prefix)) -lt $((10#$FROM_PREFIX)) ]]; then
    continue
  fi

  if [[ ${#SELECTED[@]} -gt 0 ]]; then
    matched=0
    for want in "${SELECTED[@]}"; do
      if [[ "$prefix" == "$want" || "$base" == "$want" ]]; then
        matched=1
        break
      fi
    done
    [[ $matched -eq 1 ]] || continue
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    log_info "[dry-run] Would run: ${base}"
  else
    log_section "Running ${base}"
    bash "$script"
  fi
done

if [[ $DRY_RUN -eq 0 ]]; then
  log_section "Running post-install self-test"
  "${REPO_DIR}/selftest.sh" || log_warn "Some self-test checks reported warnings/failures (expected if speakers are not yet paired)."
fi
