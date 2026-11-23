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
EQ_AUTO_BOOM="${EQ_AUTO_BOOM:-1}"
EQ_HPF_ENABLED="${EQ_HPF_ENABLED:-1}"
EQ_HPF_HZ="${EQ_HPF_HZ:-105}"
EQ_PREAMP_DB="${EQ_PREAMP_DB:--3.5}"
EQ_BAND_160_DB="${EQ_BAND_160_DB:-4.0}"
EQ_BAND_350_DB="${EQ_BAND_350_DB:-1.5}"
EQ_BAND_1000_DB="${EQ_BAND_1000_DB:--1.0}"
EQ_BAND_3200_DB="${EQ_BAND_3200_DB:--3.0}"
EQ_BAND_8000_DB="${EQ_BAND_8000_DB:-1.0}"
FC_MODE="${FC_MODE:-center_sub}"
FC_CROSSOVER_HZ="${FC_CROSSOVER_HZ:-130}"

# Detect whether the Center Front / Sub (Soundcore Boom 2, FC) is currently connected
FC_CONNECTED=0
if [[ -n "${SPEAKER_FC_MAC:-}" ]]; then
  if bt_device_info "${SPEAKER_FC_MAC}" "${SPEAKER_FC_ADAPTER:-hci1}" 2>/dev/null | grep -q 'Connected: yes'; then
    FC_CONNECTED=1
  fi
fi

# Effective satellite EQ: when EQ_AUTO_BOOM=1 and Boom 2 (FC) is connected, automatically switch
# the 4x KALLSUP cubes to the high-passed Satellite EQ (clean crossover handover, zero upper-bass mud,
# +2 dB extra clean headroom). When Boom 2 disconnects, automatically restore full Solo KALLSUP EQ.
EFF_EQ_PROFILE="solo"
EFF_HPF_ENABLED="$EQ_HPF_ENABLED"
EFF_HPF_HZ="$EQ_HPF_HZ"
EFF_PREAMP_DB="$EQ_PREAMP_DB"
EFF_B160="$EQ_BAND_160_DB"
EFF_B350="$EQ_BAND_350_DB"
EFF_B1000="$EQ_BAND_1000_DB"
EFF_B3200="$EQ_BAND_3200_DB"
EFF_B8000="$EQ_BAND_8000_DB"

if [[ "$EQ_ENABLED" == "1" && "$EQ_AUTO_BOOM" == "1" && "$FC_CONNECTED" == "1" ]]; then
  EFF_EQ_PROFILE="boom"
  EFF_HPF_ENABLED="1"
  # Hand off 10 Hz above Boom 2 crossover (default 130 -> 140 Hz) for smooth acoustic sum
  EFF_HPF_HZ=$(( FC_CROSSOVER_HZ + 10 ))
  if [[ "$EFF_HPF_HZ" -lt 120 ]]; then EFF_HPF_HZ=120; fi
  if [[ "$EFF_HPF_HZ" -gt 180 ]]; then EFF_HPF_HZ=180; fi
  EFF_PREAMP_DB="-1.5"
  EFF_B160="0.0"
  EFF_B350="0.5"
  EFF_B1000="-0.5"
  EFF_B3200="-3.0"
  EFF_B8000="1.5"
fi

mkdir -p "${STATE_RUNTIME_DIR}" 2>/dev/null || true
printf '%s\n' "$EFF_EQ_PROFILE" > "${STATE_RUNTIME_DIR}/eq_mode.state" 2>/dev/null || true

# Master input sink for AirPlay, demos, and system default:
#   filter-chain upmix -> quad_upmix_in -> quad_sink
#   psd upmix          -> quad_sink
# quad_sink holds Master Volume + Mute and feeds:
#   (1) KALLSUP 4ch EQ + HPF -> quad_kalls_sink -> 4x KALLSUP loopbacks (FL/FR/RL/RR)
#   (2) Optional Center/Sub (FC, e.g. Soundcore Boom 2) -> tapped BEFORE KALLSUP HPF -> quad_fc_bus -> quad_loopback_fc
if [[ "$UPMIX_MODE" == "filter-chain" || "$UPMIX_MODE" == "cinema_3d" ]]; then
  TARGET_SINK="quad_upmix_in"
else
  TARGET_SINK="quad_sink"
fi

if [[ "$EQ_ENABLED" == "1" ]]; then
  KALLS_LOOPBACK_SOURCE="quad_kalls_sink"
else
  KALLS_LOOPBACK_SOURCE="quad_sink"
fi

ms_to_sec() {
  python3 -c "import sys; print(f'{float(sys.argv[1]) / 1000.0:.4f}')" "$1"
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

    # 3a. 6-Stage Biquad Parametric EQ for the 4 KALLSUP satellites (taps quad_sink -> quad_kalls_sink)
    if [[ "$EQ_ENABLED" == "1" ]]; then
      local hpf_freq="$EFF_HPF_HZ"
      if [[ "$EFF_HPF_ENABLED" != "1" ]]; then
        hpf_freq="15.0"
      fi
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
            name    = eq_hpf
            label   = bq_highpass
            control = { "Freq" = ${hpf_freq} "Q" = 0.707 }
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
            control = { "Freq" = 3200.0 "Q" = 1.3 "Gain" = ${EFF_B3200} }
          }
          {
            type    = builtin
            name    = eq_b8000
            label   = bq_highshelf
            control = { "Freq" = 8000.0 "Q" = 0.707 "Gain" = ${EFF_B8000} }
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
    fi

    # 3b. Optional Filter-Chain Upmixer ("cinema_3d" Dolby-style or "filter-chain" L-R Matrix -> quad_sink)
    if [[ "$UPMIX_MODE" == "cinema_3d" ]]; then
      local rl_delay_sec rr_delay_sec
      rl_delay_sec="$(ms_to_sec "$UPMIX_REAR_DELAY_MS")"
      rr_delay_sec="$(ms_to_sec "$((UPMIX_REAR_DELAY_MS + 7))")"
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
          # Subtle front stereo widening (0.88*L - 0.10*R) expands stage wider than screen while Boom 2 anchors center
          { type = builtin name = front_fl   label = mixer       control = { "Gain 1" = 0.88 "Gain 2" = -0.10 } }
          { type = builtin name = front_fr   label = mixer       control = { "Gain 1" = -0.10 "Gain 2" = 0.88 } }
          # Pure Dolby-style side extraction cancels centered dialogue (L==R) from rears
          { type = builtin name = diff_rl    label = mixer       control = { "Gain 1" = 0.55 "Gain 2" = -0.55 } }
          { type = builtin name = diff_rr    label = mixer       control = { "Gain 1" = -0.55 "Gain 2" = 0.55 } }
          # Cinema rear spectral contour (130 Hz - 6.8 kHz) hides rear box localization & keeps sub anchored up front
          { type = builtin name = rear_hp_rl label = bq_highpass control = { "Freq" = 130.0 "Q" = 0.707 } }
          { type = builtin name = rear_hp_rr label = bq_highpass control = { "Freq" = 130.0 "Q" = 0.707 } }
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
          { type = builtin name = diff_rl label = mixer control = { "Gain 1" = 0.5 "Gain 2" = -0.5 } }
          { type = builtin name = diff_rr label = mixer control = { "Gain 1" = -0.5 "Gain 2" = 0.5 } }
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

    # 3c. Optional Center Front / Sub (FC, e.g. Soundcore Boom 2) DSP — taps quad_sink FL+FR BEFORE KALLSUP HPF!
    if [[ -n "${SPEAKER_FC_MAC:-}" || -n "${SPEAKER_FC_NODE:-}" ]]; then
      local fc_nodes=""
      local fc_links=""
      local fc_out="fc_stage2:Out"
      case "$FC_MODE" in
        sub_only)
          fc_nodes=$(cat <<EOF
          { type = builtin name = fc_sum    label = mixer       control = { "Gain 1" = 0.5 "Gain 2" = 0.5 } }
          { type = builtin name = fc_subhp  label = bq_highpass control = { "Freq" = 32.0 "Q" = 0.707 } }
          { type = builtin name = fc_lp1    label = bq_lowpass  control = { "Freq" = ${FC_CROSSOVER_HZ}.0 "Q" = 0.707 } }
          { type = builtin name = fc_stage2 label = bq_lowpass  control = { "Freq" = ${FC_CROSSOVER_HZ}.0 "Q" = 0.707 } }
EOF
)
          fc_links=$(cat <<'EOF'
          { output = "fc_sum:Out"   input = "fc_subhp:In" }
          { output = "fc_subhp:Out" input = "fc_lp1:In" }
          { output = "fc_lp1:Out"   input = "fc_stage2:In" }
EOF
)
          ;;
        center_only)
          fc_nodes=$(cat <<'EOF'
          { type = builtin name = fc_sum    label = mixer       control = { "Gain 1" = 0.5 "Gain 2" = 0.5 } }
          { type = builtin name = fc_hp     label = bq_highpass control = { "Freq" = 100.0 "Q" = 0.707 } }
          { type = builtin name = fc_stage2 label = bq_lowpass  control = { "Freq" = 6500.0 "Q" = 0.707 } }
EOF
)
          fc_links=$(cat <<'EOF'
          { output = "fc_sum:Out" input = "fc_hp:In" }
          { output = "fc_hp:Out"  input = "fc_stage2:In" }
EOF
)
          ;;
        *)
          # center_sub (default, tuned for Soundcore Boom 2): clean unity center + rich +3.0 dB sub-bass shelf
          # (32 Hz subsonic HPF + +3.0 dB shelf below crossover + +1.5 dB vocal presence @ 1.5 kHz)
          local fc_gain="0.40"
          [[ "$UPMIX_MODE" == "cinema_3d" ]] && fc_gain="0.48"
          fc_nodes=$(cat <<EOF
          { type = builtin name = fc_sum    label = mixer       control = { "Gain 1" = ${fc_gain} "Gain 2" = ${fc_gain} } }
          { type = builtin name = fc_subhp  label = bq_highpass control = { "Freq" = 32.0 "Q" = 0.707 } }
          { type = builtin name = fc_shelf  label = bq_lowshelf control = { "Freq" = ${FC_CROSSOVER_HZ}.0 "Q" = 0.707 "Gain" = 3.0 } }
          { type = builtin name = fc_stage2 label = bq_peaking  control = { "Freq" = 1500.0 "Q" = 1.1 "Gain" = 1.5 } }
EOF
)
          fc_links=$(cat <<'EOF'
          { output = "fc_sum:Out"   input = "fc_subhp:In" }
          { output = "fc_subhp:Out" input = "fc_shelf:In" }
          { output = "fc_shelf:Out" input = "fc_stage2:In" }
EOF
)
          ;;
      esac

      # Always include sample-exact (±0.02 ms) fc_delay inside filter-chain so DELAY_FC_MS can be updated
      # instantaneously LIVE via pw-cli without reloading filter-chain or interrupting playback!
      local fc_delay_sec
      fc_delay_sec="$(ms_to_sec "${DELAY_FC_MS:-0}")"
      fc_nodes="${fc_nodes}
          { type = builtin name = fc_delay  label = delay config = { \"max-delay\" = 0.25 } control = { \"Delay (s)\" = ${fc_delay_sec} } }"
      fc_links="${fc_links}
          { output = \"fc_stage2:Out\" input = \"fc_delay:In\" }"
      fc_out="fc_delay:Out"

      cat <<EOF
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Surround Center/Sub DSP"
      media.name       = "Surround Center/Sub DSP"
      filter.graph = {
        nodes = [
${fc_nodes}
        ]
        links = [
${fc_links}
        ]
        inputs  = [ "fc_sum:In 1" "fc_sum:In 2" ]
        outputs = [ "${fc_out}" ]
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

    # 3d. Non-Fallback Mono Loopbacks (4 KALLSUPs + optional FC Center/Sub speaker)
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

      local pw_node
      pw_node="$(mac_to_pw_node "$mac" "$explicit_node")"

      local cap_target="${KALLS_LOOPBACK_SOURCE}"
      local cap_pos="${ch}"
      if [[ "$ch" == "FC" ]]; then
        cap_target="quad_fc_bus"
        cap_pos="MONO"
        # FC delay lives inside Surround Center/Sub DSP (fc_delay)
        cat <<EOF
  {
    name = libpipewire-module-loopback
    args = {
      node.description = "Surround ${ch} Loopback"
      capture.props = {
        node.name           = "quad_loopback_${ch_lc}.in"
        node.group          = "quad_core"
        target.object       = "${cap_target}"
        stream.capture.sink = true
        stream.dont-remix   = true
        audio.position      = [ ${cap_pos} ]
      }
      playback.props = {
        node.name          = "quad_loopback_${ch_lc}.out"
        node.group         = "quad_bt_${ch_lc}"
        target.object      = "${pw_node}"
        node.dont-fallback = true
        node.linger        = true
        node.passive       = true
        audio.position     = [ MONO ]
      }
    }
  }
EOF
      else
        # Always include a sample-exact builtin delay node (0..250 ms) on FL/FR/RL/RR so delays update
        # instantaneously LIVE via pw-cli with zero filter-chain reload and zero audio interruption!
        local d_sec
        d_sec="$(ms_to_sec "$delay_ms")"
        cat <<EOF
  {
    name = libpipewire-module-filter-chain
    args = {
      node.description = "Surround ${ch} Loopback"
      media.name       = "Surround ${ch} Loopback"
      filter.graph = {
        nodes = [
          { type = builtin name = dly label = delay config = { "max-delay" = 0.25 } control = { "Delay (s)" = ${d_sec} } }
        ]
        inputs  = [ "dly:In" ]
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
        node.group         = "quad_bt_${ch_lc}"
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
      fi
    done

    printf ']\n'
  } > "${fc_dir}/20-airplay-surround-routing.conf"

  # 4. Client-side PSD upmix drop-ins (when UPMIX_MODE=psd)
  if [[ "$UPMIX_MODE" == "cinema_3d" ]]; then
    rm -f "${cli_dir}/20-airplay-surround-upmix.conf" "${pulse_dir}/20-airplay-surround-upmix.conf"
    log_ok "Rendered PipeWire routing (EQ=${EQ_ENABLED}, Cinema 3D Dolby-style upmix rear-delay=${UPMIX_REAR_DELAY_MS}/$((UPMIX_REAR_DELAY_MS + 7))ms)"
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

  for ch in FL FR RL RR FC; do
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

    # Update sample-exact speaker delay LIVE via pw-cli Props (zero reload, zero audio interruption!)
    local delay_var="DELAY_${ch}_MS"
    local delay_ms="${!delay_var:-0}"
    local delay_sec
    delay_sec="$(ms_to_sec "$delay_ms")"
    if command -v pw-cli >/dev/null 2>&1; then
      if [[ "$ch" == "FC" ]]; then
        local fc_in_id
        if fc_in_id="$(find_pw_node_id "quad_fc_in" 2>/dev/null)"; then
          pw-cli s "$fc_in_id" Props "{ params = [ \"fc_delay:Delay (s)\" ${delay_sec} ] }" >/dev/null 2>&1 || true
        fi
      else
        local lb_in_id
        if lb_in_id="$(find_pw_node_id "quad_loopback_${ch_lc}.in" 2>/dev/null)"; then
          pw-cli s "$lb_in_id" Props "{ params = [ \"dly:Delay (s)\" ${delay_sec} ] }" >/dev/null 2>&1 || true
        fi
      fi
    fi

    # Keep Bluetooth speaker hardware volumes matched (avoids Boom 2 booting at 22% / -36 dB cubic!)
    local mac_var="SPEAKER_${ch}_MAC"
    local node_var="SPEAKER_${ch}_NODE"
    local mac="${!mac_var:-}"
    local explicit_node="${!node_var:-}"
    if [[ -n "$mac" || -n "$explicit_node" ]]; then
      local bt_node bt_id hw_vol
      bt_node="$(mac_to_pw_node "$mac" "$explicit_node")"
      hw_vol="0.80"
      [[ "$ch" == "FC" ]] && hw_vol="0.75"
      if bt_id="$(find_pw_node_id "$bt_node" 2>/dev/null)"; then
        wpctl set-volume "$bt_id" "$hw_vol" || true
        wpctl set-mute "$bt_id" 0 || true
      fi
    fi
  done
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
