#!/usr/bin/env bash
# Render PipeWire (quad_sink, loopbacks, biquad EQ, upmix) & Shairport Sync configs
# from config/*.local and apply live volumes, mute, and speaker trims.
#
# Usage:
#   ./scripts/apply-audio.sh --render-pipewire [--restart-pipewire]
#   ./scripts/apply-audio.sh --render-shairport [--restart-shairport]
#   ./scripts/apply-audio.sh --apply-live
#   ./scripts/apply-audio.sh --all

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

DO_RENDER_PW=0
DO_RESTART_PW=0
DO_RENDER_SP=0
DO_RESTART_SP=0
DO_APPLY_LIVE=0

if [[ $# -eq 0 ]]; then
  DO_APPLY_LIVE=1
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --render-pipewire)   DO_RENDER_PW=1 ;;
    --restart-pipewire)  DO_RESTART_PW=1; DO_APPLY_LIVE=1 ;;
    --render-shairport)  DO_RENDER_SP=1 ;;
    --restart-shairport) DO_RESTART_SP=1 ;;
    --apply-live)        DO_APPLY_LIVE=1 ;;
    --all)               DO_RENDER_PW=1; DO_RESTART_PW=1; DO_RENDER_SP=1; DO_RESTART_SP=1; DO_APPLY_LIVE=1 ;;
    *) die "Unknown flag: $1" ;;
  esac
  shift
done

UPMIX_MODE="${UPMIX_MODE:-psd}"
UPMIX_REAR_DELAY_MS="${UPMIX_REAR_DELAY_MS:-15}"
AIRPLAY_NAME="${AIRPLAY_NAME:-Surround Speakers}"
SHAIRPORT_BACKEND="${SHAIRPORT_BACKEND:-pw}"
LIPSYNC_OFFSET_MS="${LIPSYNC_OFFSET_MS:--200}"
MASTER_VOLUME_PCT="${MASTER_VOLUME_PCT:-75}"
MASTER_MUTED="${MASTER_MUTED:-0}"
REAR_PRESET="${REAR_PRESET:-medium}"
REAR_GAIN_DB="${REAR_GAIN_DB:-}"

EQ_ENABLED="${EQ_ENABLED:-1}"
EQ_HPF_ENABLED="${EQ_HPF_ENABLED:-1}"
EQ_HPF_HZ="${EQ_HPF_HZ:-105}"
EQ_PREAMP_DB="${EQ_PREAMP_DB:--3.5}"
EQ_BAND_160_DB="${EQ_BAND_160_DB:-4.0}"
EQ_BAND_350_DB="${EQ_BAND_350_DB:-1.5}"
EQ_BAND_1000_DB="${EQ_BAND_1000_DB:--1.0}"
EQ_BAND_3200_DB="${EQ_BAND_3200_DB:--3.0}"
EQ_BAND_8000_DB="${EQ_BAND_8000_DB:-1.0}"

# Determine input sink for Shairport Sync & default PipeWire sink:
#   filter-chain upmix -> quad_upmix_in (-> quad_eq_in if EQ on -> quad_sink)
#   psd upmix + EQ on  -> quad_eq_in -> quad_sink
#   psd upmix + EQ off -> quad_sink
EQ_TARGET_DOWNSTREAM="quad_sink"
UPMIX_TARGET_DOWNSTREAM="quad_sink"
if [[ "$EQ_ENABLED" == "1" ]]; then
  UPMIX_TARGET_DOWNSTREAM="quad_eq_in"
fi

if [[ "$UPMIX_MODE" == "filter-chain" ]]; then
  TARGET_SINK="quad_upmix_in"
elif [[ "$EQ_ENABLED" == "1" ]]; then
  TARGET_SINK="quad_eq_in"
else
  TARGET_SINK="quad_sink"
fi

ms_to_sec() {
  python3 -c "import sys; print(f'{float(sys.argv[1]) / 1000.0:.4f}')" "$1"
}

render_pipewire() {
  local pw_dir="${HOME}/.config/pipewire/pipewire.conf.d"
  local cli_dir="${HOME}/.config/pipewire/client.conf.d"
  local pulse_dir="${HOME}/.config/pipewire/pipewire-pulse.conf.d"
  mkdir -p "$pw_dir" "$cli_dir" "$pulse_dir"

  # 1. Clock quantum / headroom tuning
  cat > "${pw_dir}/10-airplay-surround-clock.conf" <<EOF
# Managed by airplay-surround (scripts/apply-audio.sh)
context.properties = {
  default.clock.rate        = 48000
  default.clock.quantum     = ${PW_CLOCK_QUANTUM:-1024}
  default.clock.min-quantum = ${PW_CLOCK_MIN_QUANTUM:-512}
  default.clock.max-quantum = ${PW_CLOCK_MAX_QUANTUM:-2048}
}
EOF

  # 2. quad_sink (4.0 virtual sink via context.objects) + 4 non-fallback mono loopbacks
  {
    cat <<'EOF'
# Managed by airplay-surround (scripts/apply-audio.sh)
# Virtual 4.0 Surround sink + 4 dedicated non-fallback mono loopbacks to KALLSUP BT speakers.
context.objects = [
  {
    factory = adapter
    args = {
      factory.name            = support.null-audio-sink
      node.name               = "quad_sink"
      node.description        = "Surround"
      media.class             = Audio/Sink
      object.linger           = true
      audio.channels          = 4
      audio.position          = [ FL FR RL RR ]
      monitor.channel-volumes = true
      adapter.auto-port-config = {
        mode     = dsp
        monitor  = true
        position = preserve
      }
    }
  }
]

context.modules = [
EOF

    for ch in FL FR RL RR; do
      local ch_lc="${ch,,}"
      local mac_var="SPEAKER_${ch}_MAC"
      local node_var="SPEAKER_${ch}_NODE"
      local delay_var="DELAY_${ch}_MS"
      local mac="${!mac_var:-}"
      local explicit_node="${!node_var:-}"
      local delay_ms="${!delay_var:-0}"

      if [[ -z "$mac" && -z "$explicit_node" ]]; then
        continue
      fi

      local pw_node
      pw_node="$(mac_to_pw_node "$mac" "$explicit_node")"
      local delay_sec
      delay_sec="$(ms_to_sec "$delay_ms")"

      cat <<EOF
  {
    name = libpipewire-module-loopback
    args = {
      node.description = "Surround ${ch} Loopback"
      target.delay.sec = ${delay_sec}
      capture.props = {
        node.name           = "quad_loopback_${ch_lc}.in"
        target.object       = "quad_sink"
        stream.capture.sink = true
        stream.dont-remix   = true
        node.passive        = true
        audio.position      = [ ${ch} ]
      }
      playback.props = {
        node.name          = "quad_loopback_${ch_lc}.out"
        target.object      = "${pw_node}"
        node.dont-fallback = true
        node.passive       = true
        audio.position     = [ MONO ]
      }
    }
  }
EOF
    done

    printf ']\n'
  } > "${pw_dir}/20-airplay-surround-quad.conf"

  # 3. 6-Stage Biquad Parametric EQ (auto-duplicated across FL FR RL RR by PipeWire)
  if [[ "$EQ_ENABLED" == "1" ]]; then
    local hpf_freq="$EQ_HPF_HZ"
    if [[ "$EQ_HPF_ENABLED" != "1" ]]; then
      hpf_freq="15.0"
    fi
    cat > "${pw_dir}/25-airplay-surround-eq.conf" <<EOF
# Managed by airplay-surround (scripts/apply-audio.sh)
# 6-stage biquad parametric EQ tuned for IKEA KALLSUP (1.8" 3W full-range mono cubes).
# Every node is 1-in/1-out and inputs/outputs are omitted so PipeWire clones the chain across 4 channels.
context.modules = [
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Surround EQ"
      media.name       = "Surround EQ"
      audio.channels   = 4
      audio.position   = [ FL FR RL RR ]
      filter.graph = {
        nodes = [
          {
            type    = builtin
            name    = eq_preamp
            label   = bq_highshelf
            control = { "Freq" = 5.0 "Q" = 0.707 "Gain" = ${EQ_PREAMP_DB} }
          }
          {
            type    = builtin
            name    = eq_hpf
            label   = bq_highpass
            control = { "Freq" = ${hpf_freq} "Q" = 0.707 }
          }
          {
            type    = builtin
            name    = eq_b160
            label   = bq_peaking
            control = { "Freq" = 160.0 "Q" = 1.1 "Gain" = ${EQ_BAND_160_DB} }
          }
          {
            type    = builtin
            name    = eq_b350
            label   = bq_peaking
            control = { "Freq" = 350.0 "Q" = 1.1 "Gain" = ${EQ_BAND_350_DB} }
          }
          {
            type    = builtin
            name    = eq_b1000
            label   = bq_peaking
            control = { "Freq" = 1000.0 "Q" = 1.2 "Gain" = ${EQ_BAND_1000_DB} }
          }
          {
            type    = builtin
            name    = eq_b3200
            label   = bq_peaking
            control = { "Freq" = 3200.0 "Q" = 1.3 "Gain" = ${EQ_BAND_3200_DB} }
          }
          {
            type    = builtin
            name    = eq_b8000
            label   = bq_highshelf
            control = { "Freq" = 8000.0 "Q" = 0.707 "Gain" = ${EQ_BAND_8000_DB} }
          }
        ]
        links = [
          { output = "eq_preamp:Out" input = "eq_hpf:In" }
          { output = "eq_hpf:Out"    input = "eq_b160:In" }
          { output = "eq_b160:Out"   input = "eq_b350:In" }
          { output = "eq_b350:Out"   input = "eq_b1000:In" }
          { output = "eq_b1000:Out"  input = "eq_b3200:In" }
          { output = "eq_b3200:Out"  input = "eq_b8000:In" }
        ]
      }
      capture.props = {
        node.name      = "quad_eq_in"
        media.class    = Audio/Sink
        audio.channels = 4
        audio.position = [ FL FR RL RR ]
      }
      playback.props = {
        node.name          = "quad_eq_out"
        target.object      = "${EQ_TARGET_DOWNSTREAM}"
        node.passive       = true
        node.dont-fallback = true
        stream.dont-remix  = true
        audio.channels     = 4
        audio.position     = [ FL FR RL RR ]
      }
    }
  }
]
EOF
    log_ok "Rendered 6-stage PipeWire biquad EQ (HPF=${hpf_freq}Hz, preamp=${EQ_PREAMP_DB}dB)"
  else
    rm -f "${pw_dir}/25-airplay-surround-eq.conf"
    log_info "PipeWire EQ bypassed (EQ_ENABLED=0)"
  fi

  # 4. Stereo -> Quad upmix (built-in PSD preferred, filter-chain fallback)
  if [[ "$UPMIX_MODE" == "filter-chain" ]]; then
    rm -f "${cli_dir}/20-airplay-surround-upmix.conf" "${pulse_dir}/20-airplay-surround-upmix.conf"
    local rear_delay_sec
    rear_delay_sec="$(ms_to_sec "$UPMIX_REAR_DELAY_MS")"
    sed \
      -e "s|\"Delay (s)\" = 0.015|\"Delay (s)\" = ${rear_delay_sec}|g" \
      -e "s|target.object      = \"quad_sink\"|target.object      = \"${UPMIX_TARGET_DOWNSTREAM}\"|g" \
      "${CONFIG_DIR}/pipewire/30-upmix-filter-chain.conf.example" \
      > "${pw_dir}/30-airplay-surround-upmix-fc.conf"
    log_ok "Rendered PipeWire filter-chain stereo->quad upmix (delay=${rear_delay_sec}s -> ${UPMIX_TARGET_DOWNSTREAM})"
  else
    rm -f "${pw_dir}/30-airplay-surround-upmix-fc.conf"
    local upmix_conf
    upmix_conf=$(cat <<EOF
# Managed by airplay-surround (scripts/apply-audio.sh)
stream.properties = {
  channelmix.upmix        = true
  channelmix.upmix-method = psd
  channelmix.rear-delay   = ${UPMIX_REAR_DELAY_MS}.0
}
EOF
)
    printf '%s\n' "$upmix_conf" > "${cli_dir}/20-airplay-surround-upmix.conf"
    printf '%s\n' "$upmix_conf" > "${pulse_dir}/20-airplay-surround-upmix.conf"
    log_ok "Rendered PipeWire PSD upmix (rear-delay=${UPMIX_REAR_DELAY_MS}ms)"
  fi
}

render_shairport() {
  local sp_dir="${HOME}/.config/shairport-sync"
  mkdir -p "$sp_dir"

  local offset_sec
  offset_sec="$(ms_to_sec "$LIPSYNC_OFFSET_MS")"

  # Detect exact backend name supported by installed shairport-sync (5.x uses "pipewire"/"pulseaudio", 4.x uses "pw"/"pa")
  local backend="$SHAIRPORT_BACKEND"
  if command -v shairport-sync >/dev/null 2>&1; then
    local help_out
    help_out="$(shairport-sync -h 2>&1 || true)"
    if [[ "$backend" == "pw" || "$backend" == "pipewire" ]]; then
      if printf '%s\n' "$help_out" | grep -qE '^\s+pipewire\b'; then
        backend="pipewire"
      elif printf '%s\n' "$help_out" | grep -qE '^\s+pw\b'; then
        backend="pw"
      elif printf '%s\n' "$help_out" | grep -qE '^\s+pulseaudio\b'; then
        log_warn "shairport-sync lacks PipeWire backend; falling back to pulseaudio"
        backend="pulseaudio"
      else
        log_warn "shairport-sync lacks PipeWire backend; falling back to pa"
        backend="pa"
      fi
    elif [[ "$backend" == "pa" || "$backend" == "pulseaudio" ]]; then
      if printf '%s\n' "$help_out" | grep -qE '^\s+pulseaudio\b'; then
        backend="pulseaudio"
      else
        backend="pa"
      fi
    fi
  fi

  cat > "${sp_dir}/shairport-sync.conf" <<EOF
// Managed by airplay-surround (scripts/apply-audio.sh)
general = {
  name = "${AIRPLAY_NAME}";
  output_backend = "${backend}";
  audio_backend_latency_offset_in_seconds = ${offset_sec};
  interpolation = "soxr";
  volume_range_db = 60;
};

pw = {
  application_name = "AirPlay Surround";
  node_name = "AirPlay Surround";
  sink_target = "${TARGET_SINK}";
};

pipewire = {
  application_name = "AirPlay Surround";
  node_name = "AirPlay Surround";
  sink_target = "${TARGET_SINK}";
};

pa = {
  application_name = "AirPlay Surround";
  sink = "${TARGET_SINK}";
};

sessioncontrol = {
  run_this_before_entering_active_state = "${REPO_DIR}/scripts/shairport-hook.sh active";
  run_this_after_exiting_active_state = "${REPO_DIR}/scripts/shairport-hook.sh idle";
  wait_for_completion = "no";
};
EOF
  log_ok "Rendered ${sp_dir}/shairport-sync.conf (name=\"${AIRPLAY_NAME}\", backend=${backend}, offset=${offset_sec}s, target=${TARGET_SINK})"
}

find_pw_node_id() {
  local target_name="$1"
  command -v pw-dump >/dev/null 2>&1 || return 1
  pw-dump Node 2>/dev/null | python3 -c '
import json, sys
want = sys.argv[1]
try:
    objs = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for o in objs:
    props = (o.get("info") or {}).get("props") or {}
    if props.get("node.name") == want:
        print(o["id"])
        sys.exit(0)
sys.exit(1)
' "$target_name"
}

apply_live() {
  if ! command -v wpctl >/dev/null 2>&1; then
    log_warn "wpctl not found; skipping live audio parameter application."
    return 0
  fi

  local sink_id
  if sink_id="$(find_pw_node_id "$TARGET_SINK" 2>/dev/null)"; then
    wpctl set-default "$sink_id" || true
    log_info "Default sink set to ${TARGET_SINK} (id=${sink_id})"
  fi

  local quad_id
  if quad_id="$(find_pw_node_id "quad_sink" 2>/dev/null)"; then
    local master_lin
    master_lin="$(python3 -c "import sys; v=max(0,min(100,float(sys.argv[1]))); print(f'{v/100.0:.3f}')" "$MASTER_VOLUME_PCT")"
    wpctl set-volume "$quad_id" "$master_lin" || true
    wpctl set-mute "$quad_id" "${MASTER_MUTED}" || true
    log_info "Master volume=${MASTER_VOLUME_PCT}% muted=${MASTER_MUTED} on quad_sink"
  fi

  local rear_db
  if [[ "$REAR_PRESET" == "custom" && -n "$REAR_GAIN_DB" ]]; then
    rear_db="$REAR_GAIN_DB"
  else
    rear_db="$(rear_preset_db "$REAR_PRESET")"
  fi

  for ch in FL FR RL RR; do
    local ch_lc="${ch,,}"
    local trim_var="TRIM_${ch}_DB"
    local trim_db="${!trim_var:-0.0}"
    local total_db="$trim_db"
    if [[ "$ch" == "RL" || "$ch" == "RR" ]]; then
      total_db="$(python3 -c "import sys; print(f'{float(sys.argv[1])+float(sys.argv[2]):.2f}')" "$trim_db" "$rear_db")"
    fi
    local lin_gain
    lin_gain="$(db_to_linear "$total_db")"

    local lb_id
    if lb_id="$(find_pw_node_id "quad_loopback_${ch_lc}.out" 2>/dev/null)"; then
      wpctl set-volume "$lb_id" "$lin_gain" || true
      wpctl set-mute "$lb_id" 0 || true
      log_info "Speaker ${ch}: total=${total_db} dB (linear=${lin_gain}) on node ${lb_id}"
    fi
  done
}

if [[ $DO_RENDER_PW -eq 1 ]]; then
  render_pipewire
fi

if [[ $DO_RESTART_PW -eq 1 ]]; then
  log_info "Restarting PipeWire & WirePlumber..."
  systemctl --user restart pipewire pipewire-pulse wireplumber
  for _ in $(seq 1 16); do
    if find_pw_node_id "$TARGET_SINK" >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
  done
fi

if [[ $DO_RENDER_SP -eq 1 ]]; then
  render_shairport
fi

if [[ $DO_RESTART_SP -eq 1 ]]; then
  if systemctl --user list-unit-files airplay-surround-shairport.service >/dev/null 2>&1; then
    systemctl --user restart airplay-surround-shairport.service || true
    log_info "Restarted airplay-surround-shairport.service"
  fi
fi

if [[ $DO_APPLY_LIVE -eq 1 ]]; then
  apply_live
fi
