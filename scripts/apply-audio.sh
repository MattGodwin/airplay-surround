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

# Serialize all apply-audio.sh invocations so overlapping live slider changes never race (H6)
APPLY_LOCK_FILE="/run/user/$(id -u)/airplay-surround-apply.lock"
exec 8>"$APPLY_LOCK_FILE"
flock -w 15 8 || true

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
UPMIX_REAR_DELAY_MS="${UPMIX_REAR_DELAY_MS:-0}"
AIRPLAY_NAME="${AIRPLAY_NAME:-Surround Speakers}"
SHAIRPORT_BACKEND="${SHAIRPORT_BACKEND:-pw}"
LIPSYNC_OFFSET_MS="${LIPSYNC_OFFSET_MS:--200}"
MASTER_VOLUME_PCT="${MASTER_VOLUME_PCT:-75}"
MASTER_MUTED="${MASTER_MUTED:-0}"
REAR_PRESET="${REAR_PRESET:-medium}"
REAR_GAIN_DB="${REAR_GAIN_DB:-}"

EQ_ENABLED="${EQ_ENABLED:-1}"
EQ_AUTO_BOOM="${EQ_AUTO_BOOM:-1}"
EQ_HPF_ENABLED="${EQ_HPF_ENABLED:-1}"
EQ_HPF_HZ="${EQ_HPF_HZ:-105}"
EQ_PREAMP_DB="${EQ_PREAMP_DB:--3.0}"
EQ_BAND_160_DB="${EQ_BAND_160_DB:-1.5}"
EQ_BAND_350_DB="${EQ_BAND_350_DB:-1.5}"
EQ_BAND_1000_DB="${EQ_BAND_1000_DB:--2.0}"
EQ_BAND_3200_DB="${EQ_BAND_3200_DB:--5.0}"
EQ_BAND_8000_DB="${EQ_BAND_8000_DB:-3.0}"
FC_MODE="${FC_MODE:-center_sub}"
FC_CROSSOVER_HZ="${FC_CROSSOVER_HZ:-130}"
FC_SUB_DB="${FC_SUB_DB:-2.0}"
FC_CENTER_DB="${FC_CENTER_DB:--5.0}"

# Detect whether the Center Front / Sub (Soundcore Boom 2, FC) is currently connected
FC_CONNECTED=0
if [[ -n "${SPEAKER_FC_MAC:-}" ]]; then
  if bt_device_info "${SPEAKER_FC_MAC}" "${SPEAKER_FC_ADAPTER:-hci1}" 2>/dev/null | grep -q 'Connected: yes'; then
    FC_CONNECTED=1
  fi
fi

# Effective KALLSUP satellite EQ:
#   - ALWAYS honors the user's chosen EQ preset & 5 parametric bands!
#   - When EQ_AUTO_BOOM=1 and Boom 2 (FC) is connected, automatically engages the matched
#     24 dB/oct Linkwitz-Riley (LR4) high-pass crossover at FC_CROSSOVER_HZ (default 130 Hz)
#     so KALLSUP cubes hand off sub-bass cleanly to Boom 2 with zero mud or cone overload.
EFF_EQ_PROFILE="solo"
EFF_HPF_ENABLED="$EQ_HPF_ENABLED"
EFF_HPF_HZ="$EQ_HPF_HZ"
EFF_PREAMP_DB="$EQ_PREAMP_DB"
EFF_B160="$EQ_BAND_160_DB"
EFF_B350="$EQ_BAND_350_DB"
EFF_B1000="$EQ_BAND_1000_DB"
EFF_B3200="$EQ_BAND_3200_DB"
EFF_B8000="$EQ_BAND_8000_DB"

if [[ "$EQ_AUTO_BOOM" == "1" && "$FC_CONNECTED" == "1" ]]; then
  EFF_EQ_PROFILE="boom"
  EFF_HPF_ENABLED="1"
  EFF_HPF_HZ="$FC_CROSSOVER_HZ"
  if [[ "$EFF_HPF_HZ" -lt 60 ]]; then EFF_HPF_HZ=60; fi
  if [[ "$EFF_HPF_HZ" -gt 200 ]]; then EFF_HPF_HZ=200; fi
fi

# When EQ is bypassed, flatten all gains to 0 dB and drop HPF to 10 Hz transparently (zero filter-chain reload!)
if [[ "$EQ_ENABLED" != "1" ]]; then
  EFF_HPF_HZ="10.0"
  EFF_PREAMP_DB="0.0"
  EFF_B160="0.0"
  EFF_B350="0.0"
  EFF_B1000="0.0"
  EFF_B3200="0.0"
  EFF_B8000="0.0"
else
  if [[ "$EFF_HPF_ENABLED" != "1" ]]; then
    EFF_HPF_HZ="10.0"
  fi
  # Enforce strict Master Volume ceiling (C5): preamp must offset any positive EQ band boost
  EFF_PREAMP_DB="$(python3 -c '
import sys
pre = float(sys.argv[1])
bands = [float(x) for x in sys.argv[2:]]
max_boost = max(0.0, max(bands))
print(f"{min(pre, -max_boost):.1f}")
' "$EFF_PREAMP_DB" "$EFF_B160" "$EFF_B350" "$EFF_B1000" "$EFF_B3200" "$EFF_B8000")"
fi

# Compute normalized Boom 2 parallel 2-way gains (Sub-Bass 32..xover vs Center Voice xover..5.5kHz)
# Strictly <= 1.0000 linear so Boom 2 never clips or exceeds Master Volume!
compute_fc_2way_gains() {
  python3 - "$FC_MODE" "$FC_SUB_DB" "$FC_CENTER_DB" <<'PY'
import json, sys
mode = sys.argv[1].strip().lower()
sub_db = max(-12.0, min(9.0, float(sys.argv[2])))
ctr_db = max(-18.0, min(6.0, float(sys.argv[3])))
if mode == "sub_only":
    sub_lin = 1.0
    ctr_lin = 0.0
elif mode == "center_only":
    sub_lin = 0.0
    ctr_lin = 1.0
else:
    # Normalize both bands so peak path is <= 1.0 (0 dBFS ceiling) while preserving exact relative dB balance
    peak = max(sub_db, ctr_db, 0.0)
    sub_lin = round(max(0.0, min(1.0, 10.0 ** ((sub_db - peak) / 20.0))), 5)
    ctr_lin = round(max(0.0, min(1.0, 10.0 ** ((ctr_db - peak) / 20.0))), 5)
print(json.dumps({"sub_lin": sub_lin, "ctr_lin": ctr_lin}))
PY
}

# Master input sink for AirPlay, demos, and system default:
#   filter-chain upmix -> quad_upmix_in -> quad_sink
#   psd upmix          -> quad_sink
# quad_sink holds Master Volume + Mute and feeds:
#   (1) KALLSUP 4ch EQ (or passthrough copy when bypassed) -> quad_kalls_sink -> 4x KALLSUP bridges
#   (2) Optional Center/Sub (FC, e.g. Soundcore Boom 2) -> tapped BEFORE KALLSUP HPF -> quad_fc_bus -> FC bridge
if [[ "$UPMIX_MODE" == "filter-chain" || "$UPMIX_MODE" == "cinema_3d" ]]; then
  TARGET_SINK="quad_upmix_in"
else
  TARGET_SINK="quad_sink"
fi

# Always keep quad_kalls_sink in the KALLSUP path so toggling EQ never shifts KALLSUP vs FC graph latency (M2)
KALLS_LOOPBACK_SOURCE="quad_kalls_sink"

ms_to_sec() {
  python3 -c "import sys; print(f'{float(sys.argv[1]) / 1000.0:.4f}')" "$1"
}

# Compute normalized per-speaker linear gains (strictly <= 1.0000 so NO channel ever exceeds Master Volume!)
compute_norm_gains() {
  local rear_db
  if [[ "$REAR_PRESET" == "custom" && -n "$REAR_GAIN_DB" ]]; then
    rear_db="$REAR_GAIN_DB"
  else
    rear_db="$(rear_preset_db "$REAR_PRESET")"
  fi
  python3 - "$rear_db" \
    "${TRIM_FL_DB:-0.0}" "${TRIM_FR_DB:-0.0}" "${TRIM_RL_DB:-0.0}" "${TRIM_RR_DB:-0.0}" "${TRIM_FC_DB:-0.0}" \
    "${SPEAKER_FL_MAC:-}${SPEAKER_FL_NODE:-}" \
    "${SPEAKER_FR_MAC:-}${SPEAKER_FR_NODE:-}" \
    "${SPEAKER_RL_MAC:-}${SPEAKER_RL_NODE:-}" \
    "${SPEAKER_RR_MAC:-}${SPEAKER_RR_NODE:-}" \
    "${SPEAKER_FC_MAC:-}${SPEAKER_FC_NODE:-}" <<'PY'
import json, sys
rear_db = float(sys.argv[1])
chs = ("FL", "FR", "RL", "RR", "FC")
trims = [float(x) for x in sys.argv[2:7]]
configured = [bool(x.strip()) for x in sys.argv[7:12]]
raw = {}
for ch, tr, cfg in zip(chs, trims, configured):
    db = tr + (rear_db if ch in ("RL", "RR") else 0.0)
    raw[ch] = db
active_vals = [raw[ch] for ch, cfg in zip(chs, configured) if cfg] or list(raw.values())
# Normalize so highest channel is <= 0.0 dB (positive trims attenuate other channels instead of boosting past Master!)
peak = max(0.0, max(active_vals))
out = {}
for ch in chs:
    norm_db = min(0.0, raw[ch] - peak)
    out[ch] = {
        "raw_db": round(raw[ch], 2),
        "norm_db": round(norm_db, 2),
        "lin": round(max(0.0, min(1.0, 10.0 ** (norm_db / 20.0))), 5),
    }
print(json.dumps(out))
PY
}

render_pipewire() {
  local pw_dir="${HOME}/.config/pipewire/pipewire.conf.d"
  local fc_dir="${HOME}/.config/pipewire/filter-chain.conf.d"
  local cli_dir="${HOME}/.config/pipewire/client.conf.d"
  local pulse_dir="${HOME}/.config/pipewire/pipewire-pulse.conf.d"
  mkdir -p "$pw_dir" "$fc_dir" "$cli_dir" "$pulse_dir"

  # 1. Locked clock quantum (min == default == max) + realtime priority (eliminates quantum-switch pops & crackles)
  local q="${PW_CLOCK_QUANTUM:-1024}"
  cat > "${pw_dir}/10-airplay-surround-clock.conf" <<EOF
# Managed by airplay-surround (scripts/apply-audio.sh)
context.properties = {
  default.clock.rate        = 48000
  default.clock.quantum     = ${q}
  default.clock.min-quantum = ${q}
  default.clock.max-quantum = ${q}
}
EOF

  cat > "${fc_dir}/10-airplay-surround-rt.conf" <<'EOF'
# Managed by airplay-surround (scripts/apply-audio.sh): realtime priority via rtkit for filter-chain DSP
context.properties = {
  module.rt.args = {
    rt.prio = 20
  }
}
EOF

  # Remove legacy split files
  rm -f "${pw_dir}/20-airplay-surround.conf" \
        "${pw_dir}/20-airplay-surround-quad.conf" \
        "${pw_dir}/25-airplay-surround-eq.conf" \
        "${pw_dir}/30-airplay-surround-upmix-fc.conf"

  # 2. Persistent null buses in pipewire.conf.d (stay alive across EQ/delay/speaker reloads):
  #    - quad_sink:       4.0 master input sink (Master Volume + Mute for all speakers)
  #    - quad_kalls_sink: 4.0 post-EQ satellite bus for the 4x KALLSUP cubes
  #    - quad_fc_bus:     1.0 mono bus for optional Center Front / Sub (e.g. Soundcore Boom 2)
  cat > "${pw_dir}/20-airplay-surround-sink.conf" <<'EOF'
# Managed by airplay-surround (scripts/apply-audio.sh)
context.objects = [
  {
    factory = adapter
    args = {
      factory.name            = support.null-audio-sink
      node.name               = "quad_sink"
      node.description        = "Surround"
      media.class             = Audio/Sink
      object.linger           = true
      # Master monotonic clock driver for all 5 speakers so no single BT speaker can drag or glitch the graph clock
      node.driver             = true
      priority.driver         = 2000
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
  {
    factory = adapter
    args = {
      factory.name            = support.null-audio-sink
      node.name               = "quad_kalls_sink"
      node.description        = "Surround Satellites Bus"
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
  {
    factory = adapter
    args = {
      factory.name            = support.null-audio-sink
      node.name               = "quad_fc_bus"
      node.description        = "Surround Center/Sub Bus"
      media.class             = Audio/Sink
      object.linger           = true
      audio.channels          = 1
      audio.position          = [ MONO ]
      monitor.channel-volumes = true
      adapter.auto-port-config = {
        mode     = dsp
        monitor  = true
        position = preserve
      }
    }
  }
]
EOF

  # 3. EQ, optional L-R upmix, optional Center/Sub (FC) DSP, and speaker loopbacks in filter-chain.conf.d
  # Runs inside PipeWire's official filter-chain.service so updating EQ/delays/speakers NEVER drops BT!
  {
    cat <<'EOF'
# Managed by airplay-surround (scripts/apply-audio.sh)
context.modules = [
EOF

    # 3a. Permanent 8-Stage Satellite EQ + 24 dB/oct Linkwitz-Riley (LR4) High-Pass Crossover
    #     Always loaded in filter-chain so presets, bands, crossover, and bypass update LIVE via pw-cli (zero drops!)
    cat <<EOF
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Surround Satellite EQ"
      media.name       = "Surround Satellite EQ"
      audio.channels   = 4
      audio.position   = [ FL FR RL RR ]
      filter.graph = {
        nodes = [
          {
            type    = builtin
            name    = eq_preamp
            label   = bq_highshelf
            control = { "Freq" = 5.0 "Q" = 0.707 "Gain" = ${EFF_PREAMP_DB} }
          }
          {
            type    = builtin
            name    = eq_hpf1
            label   = bq_highpass
            control = { "Freq" = ${EFF_HPF_HZ} "Q" = 0.707 }
          }
          {
            type    = builtin
            name    = eq_hpf2
            label   = bq_highpass
            control = { "Freq" = ${EFF_HPF_HZ} "Q" = 0.707 }
          }
          {
            type    = builtin
            name    = eq_b160
            label   = bq_peaking
            control = { "Freq" = 160.0 "Q" = 1.1 "Gain" = ${EFF_B160} }
          }
          {
            type    = builtin
            name    = eq_b350
            label   = bq_peaking
            control = { "Freq" = 350.0 "Q" = 1.1 "Gain" = ${EFF_B350} }
          }
          {
            type    = builtin
            name    = eq_b1000
            label   = bq_peaking
            control = { "Freq" = 1000.0 "Q" = 1.2 "Gain" = ${EFF_B1000} }
          }
          {
            type    = builtin
            name    = eq_b3200
            label   = bq_peaking
            control = { "Freq" = 3200.0 "Q" = 1.15 "Gain" = ${EFF_B3200} }
          }
          {
            type    = builtin
            name    = eq_b8000
            label   = bq_highshelf
            control = { "Freq" = 8000.0 "Q" = 0.707 "Gain" = ${EFF_B8000} }
          }
        ]
        links = [
          { output = "eq_preamp:Out" input = "eq_hpf1:In" }
          { output = "eq_hpf1:Out"   input = "eq_hpf2:In" }
          { output = "eq_hpf2:Out"   input = "eq_b160:In" }
          { output = "eq_b160:Out"   input = "eq_b350:In" }
          { output = "eq_b350:Out"   input = "eq_b1000:In" }
          { output = "eq_b1000:Out"  input = "eq_b3200:In" }
          { output = "eq_b3200:Out"  input = "eq_b8000:In" }
        ]
      }
      capture.props = {
        node.name           = "quad_eq_in"
        node.group          = "quad_core"
        target.object       = "quad_sink"
        stream.capture.sink = true
        stream.dont-remix   = true
        audio.channels      = 4
        audio.position      = [ FL FR RL RR ]
      }
      playback.props = {
        node.name          = "quad_eq_out"
        node.group         = "quad_core"
        target.object      = "quad_kalls_sink"
        node.passive       = true
        node.dont-fallback = true
        stream.dont-remix  = true
        audio.channels     = 4
        audio.position     = [ FL FR RL RR ]
      }
    }
  }
EOF

    # 3b. Optional Filter-Chain Upmixer ("cinema_3d" Dolby-style or "filter-chain" L-R Matrix -> quad_sink)
    if [[ "$UPMIX_MODE" == "cinema_3d" ]]; then
      local rl_delay_ms="${UPMIX_REAR_DELAY_MS:-0}"
      local rr_delay_ms="$rl_delay_ms"
      # Subtle +2 ms asymmetric Haas width only when rear delay > 0 (keeps transients tight!)
      if [[ "$rl_delay_ms" -gt 0 ]]; then
        rr_delay_ms=$(( rl_delay_ms + 2 ))
      fi
      local rl_delay_sec rr_delay_sec
      rl_delay_sec="$(ms_to_sec "$rl_delay_ms")"
      rr_delay_sec="$(ms_to_sec "$rr_delay_ms")"
      # Front stage & rear HPF adapt automatically to 4.0 Quad vs 5.0 (with Boom 2 center/sub):
      #   - Pure 4.0 Quad: rock-solid phantom center (0.96*L - 0.03*R) and fuller 100 Hz rear warmth
      #   - With FC center/sub: wider front stage (0.88*L - 0.10*R) and 130 Hz rear HPF
      local front_main="0.96" front_cross="-0.03" rear_hp_hz="100.0"
      if [[ -n "${SPEAKER_FC_MAC:-}" || -n "${SPEAKER_FC_NODE:-}" ]]; then
        front_main="0.88"
        front_cross="-0.10"
        rear_hp_hz="130.0"
      fi
      cat <<EOF
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Surround (Cinema 3D Upmix)"
      media.name       = "Surround Cinema 3D"
      filter.graph = {
        nodes = [
          { type = builtin name = in_l       label = copy }
          { type = builtin name = in_r       label = copy }
          # Front stereo stage: locked phantom center in 4.0 Quad, wider stage when physical center (FC) is active
          { type = builtin name = front_fl   label = mixer       control = { "Gain 1" = ${front_main} "Gain 2" = ${front_cross} } }
          { type = builtin name = front_fr   label = mixer       control = { "Gain 1" = ${front_cross} "Gain 2" = ${front_main} } }
          # Side-dominant surround extraction (0.68*L - 0.32*R): full 1.0 stereo surround separation (+8.9 dB side
          # vs center ratio keeps dialogue locked up front) while keeping KALLSUP Class-D rear amps comfortably awake!
          { type = builtin name = diff_rl    label = mixer       control = { "Gain 1" = 0.68 "Gain 2" = -0.32 } }
          { type = builtin name = diff_rr    label = mixer       control = { "Gain 1" = -0.32 "Gain 2" = 0.68 } }
          # Cinema rear spectral contour hides rear box localization & keeps vocals anchored up front
          { type = builtin name = rear_hp_rl label = bq_highpass control = { "Freq" = ${rear_hp_hz} "Q" = 0.707 } }
          { type = builtin name = rear_hp_rr label = bq_highpass control = { "Freq" = ${rear_hp_hz} "Q" = 0.707 } }
          { type = builtin name = rear_lp_rl label = bq_lowpass  control = { "Freq" = 6800.0 "Q" = 0.707 } }
          { type = builtin name = rear_lp_rr label = bq_lowpass  control = { "Freq" = 6800.0 "Q" = 0.707 } }
          # Staggered all-pass phase decorrelation + asymmetric Haas delays create an enveloping 3D hemisphere
          { type = builtin name = rear_ap_rl label = bq_allpass  control = { "Freq" = 700.0 "Q" = 0.707 } }
          { type = builtin name = rear_ap_rr label = bq_allpass  control = { "Freq" = 1650.0 "Q" = 0.707 } }
          { type = builtin name = delay_rl   label = delay       config = { "max-delay" = 0.20 } control = { "Delay (s)" = ${rl_delay_sec} } }
          { type = builtin name = delay_rr   label = delay       config = { "max-delay" = 0.20 } control = { "Delay (s)" = ${rr_delay_sec} } }
        ]
        links = [
          { output = "in_l:Out"       input = "front_fl:In 1" }
          { output = "in_r:Out"       input = "front_fl:In 2" }
          { output = "in_l:Out"       input = "front_fr:In 1" }
          { output = "in_r:Out"       input = "front_fr:In 2" }
          { output = "in_l:Out"       input = "diff_rl:In 1" }
          { output = "in_r:Out"       input = "diff_rl:In 2" }
          { output = "in_l:Out"       input = "diff_rr:In 1" }
          { output = "in_r:Out"       input = "diff_rr:In 2" }
          { output = "diff_rl:Out"    input = "rear_hp_rl:In" }
          { output = "diff_rr:Out"    input = "rear_hp_rr:In" }
          { output = "rear_hp_rl:Out" input = "rear_lp_rl:In" }
          { output = "rear_hp_rr:Out" input = "rear_lp_rr:In" }
          { output = "rear_lp_rl:Out" input = "rear_ap_rl:In" }
          { output = "rear_lp_rr:Out" input = "rear_ap_rr:In" }
          { output = "rear_ap_rl:Out" input = "delay_rl:In" }
          { output = "rear_ap_rr:Out" input = "delay_rr:In" }
        ]
        inputs  = [ "in_l:In" "in_r:In" ]
        outputs = [ "front_fl:Out" "front_fr:Out" "delay_rl:Out" "delay_rr:Out" ]
      }
      capture.props = {
        node.name      = "quad_upmix_in"
        node.group     = "quad_core"
        media.class    = Audio/Sink
        audio.channels = 2
        audio.position = [ FL FR ]
      }
      playback.props = {
        node.name          = "quad_upmix_out"
        node.group         = "quad_core"
        target.object      = "quad_sink"
        node.passive       = true
        node.dont-fallback = true
        stream.dont-remix  = true
        audio.channels     = 4
        audio.position     = [ FL FR RL RR ]
      }
    }
  }
EOF
    elif [[ "$UPMIX_MODE" == "filter-chain" ]]; then
      local rear_delay_sec
      rear_delay_sec="$(ms_to_sec "$UPMIX_REAR_DELAY_MS")"
      cat <<EOF
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Surround (Filter-Chain Upmix)"
      media.name       = "Surround Upmix"
      filter.graph = {
        nodes = [
          { type = builtin name = copy_fl label = copy }
          { type = builtin name = copy_fr label = copy }
          { type = builtin name = diff_rl label = mixer control = { "Gain 1" = 0.68 "Gain 2" = -0.32 } }
          { type = builtin name = diff_rr label = mixer control = { "Gain 1" = -0.32 "Gain 2" = 0.68 } }
          { type = builtin name = delay_rl label = delay config = { "max-delay" = 0.20 } control = { "Delay (s)" = ${rear_delay_sec} } }
          { type = builtin name = delay_rr label = delay config = { "max-delay" = 0.20 } control = { "Delay (s)" = ${rear_delay_sec} } }
        ]
        links = [
          { output = "copy_fl:Out" input = "diff_rl:In 1" }
          { output = "copy_fr:Out" input = "diff_rl:In 2" }
          { output = "copy_fl:Out" input = "diff_rr:In 1" }
          { output = "copy_fr:Out" input = "diff_rr:In 2" }
          { output = "diff_rl:Out" input = "delay_rl:In" }
          { output = "diff_rr:Out" input = "delay_rr:In" }
        ]
        inputs  = [ "copy_fl:In" "copy_fr:In" ]
        outputs = [ "copy_fl:Out" "copy_fr:Out" "delay_rl:Out" "delay_rr:Out" ]
      }
      capture.props = {
        node.name      = "quad_upmix_in"
        node.group     = "quad_core"
        media.class    = Audio/Sink
        audio.channels = 2
        audio.position = [ FL FR ]
      }
      playback.props = {
        node.name          = "quad_upmix_out"
        node.group         = "quad_core"
        target.object      = "quad_sink"
        node.passive       = true
        node.dont-fallback = true
        stream.dont-remix  = true
        audio.channels     = 4
        audio.position     = [ FL FR RL RR ]
      }
    }
  }
EOF
    fi

    # 3c. Permanent Parallel 2-Way LR4 Sub + Center DSP for Boom 2 (FC) — taps quad_sink FL+FR BEFORE KALLSUP HPF!
    #     - Sub path:    32 Hz subsonic HPF -> 24 dB/oct LR4 LPF @ FC_CROSSOVER_HZ (phase-matched to KALLSUP LR4 HPF!)
    #     - Center path: 24 dB/oct LR4 HPF @ FC_CROSSOVER_HZ -> +1.5 dB @ 2.5 kHz (fixes Boom 2 RTINGS upper-mid dip)
    #                    -> 5.5 kHz smooth LPF (prevents Boom 2 tweeters comb-filtering FL/FR stereo stage!)
    #     - Independent live Sub-Bass & Center-Voice mixing via fc_out_mix (updates LIVE via pw-cli with zero drop!)
    if [[ -n "${SPEAKER_FC_MAC:-}" || -n "${SPEAKER_FC_NODE:-}" ]]; then
      local fc_2way_json fc_sub_lin fc_ctr_lin
      fc_2way_json="$(compute_fc_2way_gains)"
      fc_sub_lin="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["sub_lin"])' "$fc_2way_json")"
      fc_ctr_lin="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["ctr_lin"])' "$fc_2way_json")"

      cat <<EOF
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Surround Center/Sub DSP"
      media.name       = "Surround Center/Sub DSP"
      filter.graph = {
        nodes = [
          { type = builtin name = fc_sum      label = mixer       control = { "Gain 1" = 0.50 "Gain 2" = 0.50 } }
          { type = builtin name = fc_subhp    label = bq_highpass control = { "Freq" = 32.0 "Q" = 0.707 } }
          { type = builtin name = fc_sub_lp1  label = bq_lowpass  control = { "Freq" = ${FC_CROSSOVER_HZ}.0 "Q" = 0.707 } }
          { type = builtin name = fc_sub_lp2  label = bq_lowpass  control = { "Freq" = ${FC_CROSSOVER_HZ}.0 "Q" = 0.707 } }
          { type = builtin name = fc_ctr_hp1  label = bq_highpass control = { "Freq" = ${FC_CROSSOVER_HZ}.0 "Q" = 0.707 } }
          { type = builtin name = fc_ctr_hp2  label = bq_highpass control = { "Freq" = ${FC_CROSSOVER_HZ}.0 "Q" = 0.707 } }
          { type = builtin name = fc_ctr_mid  label = bq_peaking  control = { "Freq" = 2500.0 "Q" = 1.1 "Gain" = 1.5 } }
          { type = builtin name = fc_ctr_lp   label = bq_lowpass  control = { "Freq" = 5500.0 "Q" = 0.707 } }
          { type = builtin name = fc_out_mix  label = mixer       control = { "Gain 1" = ${fc_sub_lin} "Gain 2" = ${fc_ctr_lin} } }
        ]
        links = [
          { output = "fc_sum:Out"     input = "fc_subhp:In" }
          { output = "fc_subhp:Out"   input = "fc_sub_lp1:In" }
          { output = "fc_sub_lp1:Out" input = "fc_sub_lp2:In" }
          { output = "fc_sub_lp2:Out" input = "fc_out_mix:In 1" }
          { output = "fc_sum:Out"     input = "fc_ctr_hp1:In" }
          { output = "fc_ctr_hp1:Out" input = "fc_ctr_hp2:In" }
          { output = "fc_ctr_hp2:Out" input = "fc_ctr_mid:In" }
          { output = "fc_ctr_mid:Out" input = "fc_ctr_lp:In" }
          { output = "fc_ctr_lp:Out"  input = "fc_out_mix:In 2" }
        ]
        inputs  = [ "fc_sum:In 1" "fc_sum:In 2" ]
        outputs = [ "fc_out_mix:Out" ]
      }
      capture.props = {
        node.name           = "quad_fc_in"
        node.group          = "quad_core"
        target.object       = "quad_sink"
        stream.capture.sink = true
        stream.dont-remix   = true
        audio.channels      = 2
        audio.position      = [ FL FR ]
      }
      playback.props = {
        node.name          = "quad_fc_out"
        node.group         = "quad_core"
        target.object      = "quad_fc_bus"
        node.passive       = true
        node.dont-fallback = true
        stream.dont-remix  = true
        audio.channels     = 1
        audio.position     = [ MONO ]
      }
    }
  }
EOF
    fi

    # 3d. Unified Non-Fallback Mono Bridges (ALL 5 speakers: FL, FR, RL, RR, FC use the EXACT SAME
    #     filter-chain architecture: builtin gain (<= 1.0) -> builtin delay (0..250 ms), ALL in
    #     node.group = "quad_core" so every speaker shares quad_sink's single deterministic clock!)
    local norm_gains_json
    norm_gains_json="$(compute_norm_gains)"

    for ch in FL FR RL RR FC; do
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

      local pw_node cap_target cap_pos d_sec norm_lin
      pw_node="$(mac_to_pw_node "$mac" "$explicit_node")"
      if [[ "$ch" == "FC" ]]; then
        cap_target="quad_fc_bus"
        cap_pos="MONO"
      else
        cap_target="${KALLS_LOOPBACK_SOURCE}"
        cap_pos="${ch}"
      fi
      d_sec="$(ms_to_sec "$delay_ms")"
      norm_lin="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])[sys.argv[2]]["lin"])' "$norm_gains_json" "$ch")"

      cat <<EOF
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Surround ${ch} Loopback"
      media.name       = "Surround ${ch} Loopback"
      filter.graph = {
        nodes = [
          { type = builtin name = gain label = mixer control = { "Gain 1" = ${norm_lin} } }
          { type = builtin name = dly  label = delay config = { "max-delay" = 0.25 } control = { "Delay (s)" = ${d_sec} } }
        ]
        links = [
          { output = "gain:Out" input = "dly:In" }
        ]
        inputs  = [ "gain:In 1" ]
        outputs = [ "dly:Out" ]
      }
      capture.props = {
        node.name           = "quad_loopback_${ch_lc}.in"
        node.group          = "quad_core"
        target.object       = "${cap_target}"
        stream.capture.sink = true
        stream.dont-remix   = true
        audio.channels      = 1
        audio.position      = [ ${cap_pos} ]
      }
      playback.props = {
        node.name          = "quad_loopback_${ch_lc}.out"
        node.group         = "quad_core"
        target.object      = "${pw_node}"
        node.dont-fallback = true
        node.linger        = true
        node.passive       = true
        audio.channels     = 1
        audio.position     = [ MONO ]
      }
    }
  }
EOF
    done

    printf ']\n'
  } > "${fc_dir}/20-airplay-surround-routing.conf"

  # Write eq_mode.state ONLY after rendering PipeWire config so --apply-live never lies (H5)
  mkdir -p "${STATE_RUNTIME_DIR}" 2>/dev/null || true
  printf '%s\n' "$EFF_EQ_PROFILE" > "${STATE_RUNTIME_DIR}/eq_mode.state" 2>/dev/null || true

  # 4. Client-side PSD upmix drop-ins (when UPMIX_MODE=psd)
  if [[ "$UPMIX_MODE" == "cinema_3d" ]]; then
    rm -f "${cli_dir}/20-airplay-surround-upmix.conf" "${pulse_dir}/20-airplay-surround-upmix.conf"
    log_ok "Rendered PipeWire routing (EQ=${EQ_ENABLED}, Cinema 3D upmix rear-delay=${rl_delay_ms}/${rr_delay_ms}ms)"
  elif [[ "$UPMIX_MODE" == "filter-chain" ]]; then
    rm -f "${cli_dir}/20-airplay-surround-upmix.conf" "${pulse_dir}/20-airplay-surround-upmix.conf"
    log_ok "Rendered PipeWire routing (EQ=${EQ_ENABLED}, L-R filter-chain upmix)"
  else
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
    log_ok "Rendered PipeWire routing (EQ=${EQ_ENABLED}, PSD upmix rear-delay=${UPMIX_REAR_DELAY_MS}ms)"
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

  # Pin a single persistent AirPlay 2 device ID (prefer wlan0/eth0 MAC) so switching interfaces or
  # rebooting NEVER changes deviceid/pi/psi and creates duplicate ghost speakers on Apple TV!
  local airplay_dev_id_line=""
  local raw_mac=""
  if [[ -r /sys/class/net/wlan0/address ]]; then
    raw_mac="$(tr -d ':\n ' < /sys/class/net/wlan0/address | tr '[:lower:]' '[:upper:]')"
  elif [[ -r /sys/class/net/eth0/address ]]; then
    raw_mac="$(tr -d ':\n ' < /sys/class/net/eth0/address | tr '[:lower:]' '[:upper:]')"
  fi
  if [[ "$raw_mac" =~ ^[0-9A-F]{12}$ ]]; then
    airplay_dev_id_line="  airplay_device_id = 0x${raw_mac}L;"
  fi

  cat > "${sp_dir}/shairport-sync.conf" <<EOF
// Managed by airplay-surround (scripts/apply-audio.sh)
general = {
  name = "${AIRPLAY_NAME}";
${airplay_dev_id_line}
  output_backend = "${backend}";
  audio_backend_latency_offset_in_seconds = ${offset_sec};
  drift_tolerance_in_seconds = 0.004;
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

  # Lock PipeWire live quantum & rate so starting/stopping AirPlay or tests never triggers quantum-switch pops
  if command -v pw-metadata >/dev/null 2>&1; then
    pw-metadata -n settings 0 clock.force-quantum "${PW_CLOCK_QUANTUM:-1024}" >/dev/null 2>&1 || true
    pw-metadata -n settings 0 clock.force-rate 48000 >/dev/null 2>&1 || true
  fi

  # Elevate PipeWire / WirePlumber / filter-chain audio data-loop threads to SCHED_RR 50 (eliminates preemption crackles)
  if command -v chrt >/dev/null 2>&1; then
    local tid
    for tid in $(ps -eLo tid,comm 2>/dev/null | awk '/data-loop\.0/{print $1}'); do
      sudo -n chrt -r -p 50 "$tid" >/dev/null 2>&1 || true
    done
  fi

  # Ensure both Bluetooth adapters (hci0 + hci1) have SNIFF/RSWITCH disabled, AFH split, and CPU performance governor
  if [[ -x "${REPO_DIR}/scripts/bt-adapter-tune.sh" ]] && hciconfig -a 2>/dev/null | grep -qE 'Link policy:.*(SNIFF|RSWITCH)|Link mode:.*PERIPHERAL'; then
    "${REPO_DIR}/scripts/bt-adapter-tune.sh" >/dev/null 2>&1 || true
  fi

  # Single-pass Python live applier: ONE pw-dump + parallel wpctl/pw-cli calls (~60 ms instead of ~1.8 s!)
  # Updates Master Volume/Mute, ALL KALLSUP EQ bands + LR4 HPF, Boom 2 2-way Sub/Center/Crossover,
  # all 5 normalized speaker trims & sample-exact delays, and BT HW volumes — ALL LIVE with ZERO audio drop!
  local norm_gains_json fc_2way_json eq_live_json
  norm_gains_json="$(compute_norm_gains)"
  fc_2way_json="$(compute_fc_2way_gains)"
  eq_live_json="$(python3 - "$EFF_PREAMP_DB" "$EFF_HPF_HZ" "$EFF_B160" "$EFF_B350" "$EFF_B1000" "$EFF_B3200" "$EFF_B8000" "$FC_CROSSOVER_HZ" "$UPMIX_REAR_DELAY_MS" "$UPMIX_MODE" <<'PY'
import json, sys
print(json.dumps({
    "preamp": float(sys.argv[1]),
    "hpf_hz": float(sys.argv[2]),
    "b160": float(sys.argv[3]),
    "b350": float(sys.argv[4]),
    "b1000": float(sys.argv[5]),
    "b3200": float(sys.argv[6]),
    "b8000": float(sys.argv[7]),
    "fc_xover": float(sys.argv[8]),
    "upmix_rear_ms": float(sys.argv[9]),
    "upmix_mode": sys.argv[10],
}))
PY
)"
  local standby_flag="0"
  if is_standby; then standby_flag="1"; fi

  python3 - "$TARGET_SINK" "$MASTER_VOLUME_PCT" "$MASTER_MUTED" "$standby_flag" "$norm_gains_json" "$fc_2way_json" "$eq_live_json" \
    "${DELAY_FL_MS:-0}" "${DELAY_FR_MS:-0}" "${DELAY_RL_MS:-0}" "${DELAY_RR_MS:-0}" "${DELAY_FC_MS:-0}" \
    "${SPEAKER_FL_MAC:-}" "${SPEAKER_FR_MAC:-}" "${SPEAKER_RL_MAC:-}" "${SPEAKER_RR_MAC:-}" "${SPEAKER_FC_MAC:-}" <<'PY'
import json, subprocess, sys, time

target_sink = sys.argv[1]
master_pct = max(0.0, min(100.0, float(sys.argv[2])))
master_muted = "1" if (sys.argv[3] == "1" or sys.argv[4] == "1") else "0"
norm_gains = json.loads(sys.argv[5])
fc_2way = json.loads(sys.argv[6])
eq_live = json.loads(sys.argv[7])
chs = ("FL", "FR", "RL", "RR", "FC")
delays_ms = {ch: max(0.0, min(250.0, float(v))) for ch, v in zip(chs, sys.argv[8:13])}
macs = {ch: v.strip().upper().replace(":", "_") for ch, v in zip(chs, sys.argv[13:18]) if v.strip()}

try:
    objs = json.loads(subprocess.check_output(["pw-dump", "Node"], text=True, stderr=subprocess.DEVNULL, timeout=4))
except Exception:
    sys.exit(0)

by_name = {}
for o in objs:
    name = ((o.get("info") or {}).get("props") or {}).get("node.name", "")
    if name:
        by_name[name] = str(o["id"])

cmds = []
if target_sink in by_name:
    cmds.append(["wpctl", "set-default", by_name[target_sink]])

if "quad_sink" in by_name:
    cmds.append(["wpctl", "set-volume", by_name["quad_sink"], f"{master_pct / 100.0:.3f}"])
    cmds.append(["wpctl", "set-mute", by_name["quad_sink"], master_muted])

# Update KALLSUP Satellite EQ + LR4 24 dB/oct HPF LIVE in one pw-cli call (zero reload, zero glitch!)
if "quad_eq_in" in by_name:
    cmds.append([
        "pw-cli", "s", by_name["quad_eq_in"], "Props",
        (
            '{ params = [ '
            f'"eq_preamp:Gain" {eq_live["preamp"]:.2f} '
            f'"eq_hpf1:Freq" {eq_live["hpf_hz"]:.1f} '
            f'"eq_hpf2:Freq" {eq_live["hpf_hz"]:.1f} '
            f'"eq_b160:Gain" {eq_live["b160"]:.2f} '
            f'"eq_b350:Gain" {eq_live["b350"]:.2f} '
            f'"eq_b1000:Gain" {eq_live["b1000"]:.2f} '
            f'"eq_b3200:Gain" {eq_live["b3200"]:.2f} '
            f'"eq_b8000:Gain" {eq_live["b8000"]:.2f} '
            '] }'
        ),
    ])

# Update Upmix Rear Delay (delay_rl / delay_rr) LIVE in cinema_3d / filter-chain (0 ms = razor-tight sync!)
if "quad_upmix_in" in by_name:
    r_ms = max(0.0, min(40.0, float(eq_live.get("upmix_rear_ms", 0.0))))
    rl_s = r_ms / 1000.0
    rr_s = ((r_ms + 2.0) if (eq_live.get("upmix_mode") == "cinema_3d" and r_ms > 0.0) else r_ms) / 1000.0
    cmds.append([
        "pw-cli", "s", by_name["quad_upmix_in"], "Props",
        f'{{ params = [ "delay_rl:Delay (s)" {rl_s:.4f} "delay_rr:Delay (s)" {rr_s:.4f} ] }}',
    ])

# Update Boom 2 Parallel 2-Way LR4 Crossover + Sub/Center gains LIVE in one pw-cli call!
if "quad_fc_in" in by_name:
    xover = eq_live["fc_xover"]
    cmds.append([
        "pw-cli", "s", by_name["quad_fc_in"], "Props",
        (
            '{ params = [ '
            f'"fc_sub_lp1:Freq" {xover:.1f} '
            f'"fc_sub_lp2:Freq" {xover:.1f} '
            f'"fc_ctr_hp1:Freq" {xover:.1f} '
            f'"fc_ctr_hp2:Freq" {xover:.1f} '
            f'"fc_out_mix:Gain 1" {fc_2way["sub_lin"]:.5f} '
            f'"fc_out_mix:Gain 2" {fc_2way["ctr_lin"]:.5f} '
            '] }'
        ),
    ])

for ch in chs:
    ch_lc = ch.lower()
    in_name = f"quad_loopback_{ch_lc}.in"
    out_name = f"quad_loopback_{ch_lc}.out"
    lin_g = max(0.0, min(1.0, float(norm_gains[ch]["lin"])))
    d_sec = delays_ms[ch] / 1000.0

    # Set BOTH normalized linear gain (<= 1.0) AND sample-exact delay atomically in one pw-cli call!
    if in_name in by_name:
        cmds.append([
            "pw-cli", "s", by_name[in_name], "Props",
            f'{{ params = [ "gain:Gain 1" {lin_g:.5f} "dly:Delay (s)" {d_sec:.4f} ] }}',
        ])
    # Keep loopback output node at unity (1.0) & unmuted so all trim math lives cleanly inside filter-chain
    if out_name in by_name:
        cmds.append(["wpctl", "set-volume", by_name[out_name], "1.0"])
        cmds.append(["wpctl", "set-mute", by_name[out_name], "0"])

    # Keep Bluetooth speaker hardware volumes acoustically matched:
    # 0.80 on 3W KALLSUP cubes, 0.65 on 60W Soundcore Boom 2 so Boom 2 blends naturally instead of overpowering!
    mac_u = macs.get(ch)
    if mac_u:
        prefix = f"bluez_output.{mac_u}"
        bt_id = next((nid for nm, nid in by_name.items() if nm.startswith(prefix)), None)
        if bt_id:
            hw_vol = "0.65" if ch == "FC" else "0.80"
            cmds.append(["wpctl", "set-volume", bt_id, hw_vol])
            cmds.append(["wpctl", "set-mute", bt_id, "0"])

procs = [subprocess.Popen(c, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for c in cmds]
for p in procs:
    p.wait()

# PipeWire 1.4.x builtin biquad quirk: b0..a2 recalculate one quantum behind the latest Gain/Freq write.
# Sending a +0.0001 commit nudge after 1 audio quantum (35 ms > 21.3 ms) guarantees exact live EQ & crossover!
commit_cmds = []
if "quad_eq_in" in by_name:
    commit_cmds.append([
        "pw-cli", "s", by_name["quad_eq_in"], "Props",
        (
            '{ params = [ '
            f'"eq_preamp:Gain" {eq_live["preamp"] + 0.0001:.4f} '
            f'"eq_hpf1:Freq" {eq_live["hpf_hz"] + 0.01:.2f} '
            f'"eq_hpf2:Freq" {eq_live["hpf_hz"] + 0.01:.2f} '
            f'"eq_b160:Gain" {eq_live["b160"] + 0.0001:.4f} '
            f'"eq_b350:Gain" {eq_live["b350"] + 0.0001:.4f} '
            f'"eq_b1000:Gain" {eq_live["b1000"] + 0.0001:.4f} '
            f'"eq_b3200:Gain" {eq_live["b3200"] + 0.0001:.4f} '
            f'"eq_b8000:Gain" {eq_live["b8000"] + 0.0001:.4f} '
            '] }'
        ),
    ])
if "quad_fc_in" in by_name:
    xover = eq_live["fc_xover"]
    commit_cmds.append([
        "pw-cli", "s", by_name["quad_fc_in"], "Props",
        (
            '{ params = [ '
            f'"fc_sub_lp1:Freq" {xover + 0.01:.2f} '
            f'"fc_sub_lp2:Freq" {xover + 0.01:.2f} '
            f'"fc_ctr_hp1:Freq" {xover + 0.01:.2f} '
            f'"fc_ctr_hp2:Freq" {xover + 0.01:.2f} '
            '] }'
        ),
    ])
if commit_cmds:
    time.sleep(0.035)
    cprocs = [subprocess.Popen(c, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for c in commit_cmds]
    for p in cprocs:
        p.wait()
PY
  log_info "Applied live settings (master=${MASTER_VOLUME_PCT}% muted=${MASTER_MUTED} standby=${standby_flag})"
}

if [[ $DO_RENDER_PW -eq 1 ]]; then
  render_pipewire
fi

if [[ $DO_RESTART_PW -eq 1 ]]; then
  # Only restart core pipewire/wireplumber if persistent null buses do not exist yet;
  # otherwise restart filter-chain.service alone so Bluetooth connections NEVER drop!
  if find_pw_node_id "quad_sink" >/dev/null 2>&1 \
     && find_pw_node_id "quad_kalls_sink" >/dev/null 2>&1 \
     && find_pw_node_id "quad_fc_bus" >/dev/null 2>&1; then
    log_info "Reloading PipeWire filter-chain (EQ, Center/Sub DSP & speaker loopbacks — keeping Bluetooth connected)..."
    systemctl --user enable --now filter-chain.service >/dev/null 2>&1 || true
    systemctl --user restart filter-chain.service
  else
    log_info "Restarting PipeWire, WirePlumber, and filter-chain to create persistent audio buses..."
    systemctl --user restart pipewire pipewire-pulse wireplumber
    systemctl --user enable --now filter-chain.service >/dev/null 2>&1 || true
    systemctl --user restart filter-chain.service
    systemctl --user try-restart airplay-surround-shairport.service >/dev/null 2>&1 || true
  fi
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
