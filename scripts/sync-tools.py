#!/usr/bin/env python3
"""Live sync calibration tools for airplay-surround:
  1. Live rhythmic sync clicks (All 5, FL+FC, FL+FR, FL+RL, RL+RR) for instant ear-tuning.
  2. Sample-locked 5-speaker acoustic chirp probe with a unique FL double-chirp anchor
     (300 ms apart) so background noise or startup latency can NEVER cause false lock.
  3. Zero-dependency matched-filter cross-correlation analyzer for phone-mic recordings.

Usage:
  sync-tools.py --clicks all|fl-fc|fl-fr|fl-rl|rl-rr
  sync-tools.py --stop
  sync-tools.py --chirp
  sync-tools.py --ensure-wavs
"""

from __future__ import annotations

import argparse
import array
import json
import math
import os
import pathlib
import signal
import subprocess
import sys
import threading
import time
import wave
from typing import Any, Dict, List, Sequence, Tuple

SR = 48000
CHIRP_DURATION_S = 0.055
CHIRP_F0 = 600.0
CHIRP_F1 = 3600.0
# Exact sample-locked timeline inside the single 5.4s probe WAV:
#   0.40s: FL anchor #1  \  Unique 300.0 ms double-chirp lock!
#   0.70s: FL anchor #2  /  (No tap or noise spike can falsely match this!)
#   1.50s: FR            (+1.100 s from anchor #1)
#   2.40s: RL            (+2.000 s from anchor #1)
#   3.30s: RR            (+2.900 s from anchor #1)
#   4.20s: FC (Boom 2)   (+3.800 s from anchor #1; FL+FR muted at 3.70s so zero bleed!)
ANCHOR_PAIR_GAP_S = 0.300
CHIRP_OFFSETS_S = {
    "FL": 0.000,
    "FR": 1.100,
    "RL": 2.000,
    "RR": 2.900,
    "FC": 3.800,
}
CHIRP_LEAD_S = 0.400
CHIRP_ORDER = ("FL", "FR", "RL", "RR", "FC")

CLICKS_WAV_PREFIX = pathlib.Path("/tmp/airplay-surround-clicks")
CHIRP_WAV = pathlib.Path("/tmp/airplay-surround-5chirp-v2.wav")


def runtime_dir() -> pathlib.Path:
    uid = os.getuid() if hasattr(os, "getuid") else 0
    d = pathlib.Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{uid}")) / "airplay-surround"
    d.mkdir(parents=True, exist_ok=True)
    return d


def generate_chirp(
    sample_rate: int = SR,
    duration_s: float = CHIRP_DURATION_S,
    f0: float = CHIRP_F0,
    f1: float = CHIRP_F1,
    amplitude: float = 0.72,
) -> List[float]:
    """Generate a Hann-windowed log-sine chirp for sharp cross-correlation peaks."""
    n = int(round(sample_rate * duration_s))
    k = math.log(f1 / f0) / duration_s
    out: List[float] = []
    denom = max(1, n - 1)
    for i in range(n):
        t = i / sample_rate
        win = 0.5 * (1.0 - math.cos(2.0 * math.pi * i / denom))
        phase = 2.0 * math.pi * f0 * (math.exp(k * t) - 1.0) / k
        out.append(amplitude * win * math.sin(phase))
    return out


def find_pw_nodes() -> Dict[str, int]:
    """Map PipeWire node.name -> node id for loopback mutes and live delay controls."""
    try:
        out = subprocess.check_output(["pw-dump", "Node"], text=True, stderr=subprocess.DEVNULL, timeout=3)
        objs = json.loads(out)
    except Exception:
        return {}
    mapping: Dict[str, int] = {}
    for o in objs:
        props = (o.get("info") or {}).get("props") or {}
        name = props.get("node.name", "")
        if name.startswith("quad_loopback_") or name == "quad_fc_in":
            mapping[name] = int(o["id"])
    return mapping


def set_channel_mutes(nodes: Dict[str, int], active_channels: Sequence[str]) -> None:
    active_set = {c.upper() for c in active_channels}
    for ch in CHIRP_ORDER:
        nid = nodes.get(f"quad_loopback_{ch.lower()}.out")
        if nid is not None:
            mute = "0" if ch in active_set else "1"
            subprocess.run(["wpctl", "set-mute", str(nid), mute], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def set_live_delays_zero(nodes: Dict[str, int]) -> None:
    """Zero all 5 live PipeWire delay controls before probing raw acoustic speaker latency."""
    for ch in CHIRP_ORDER:
        if ch == "FC":
            nid = nodes.get("quad_fc_in")
            param = "fc_delay:Delay (s)"
        else:
            nid = nodes.get(f"quad_loopback_{ch.lower()}.in")
            param = "dly:Delay (s)"
        if nid is not None:
            subprocess.run(
                ["pw-cli", "s", str(nid), "Props", f'{{ params = [ "{param}" 0.0000 ] }}'],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )


def unmute_all_channels(nodes: Dict[str, int]) -> None:
    set_channel_mutes(nodes, CHIRP_ORDER)


def stop_sync_audio() -> None:
    st = runtime_dir() / "sync_clicks.json"
    if st.is_file():
        try:
            data = json.loads(st.read_text(encoding="utf-8"))
            pid = int(data.get("pid", 0))
            if pid > 1 and pid != os.getpid():
                try:
                    os.killpg(os.getpgid(pid), signal.SIGTERM)
                except Exception:
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except Exception:
                        pass
        except Exception:
            pass
        try:
            st.unlink()
        except OSError:
            pass
    subprocess.run(["pkill", "-f", "airplay-surround-clicks"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    unmute_all_channels(find_pw_nodes())


def ensure_clicks_wav(mode: str, duration_s: int = 30) -> pathlib.Path:
    """Create a 4-channel 48 kHz rhythmic woodblock click track (2 clicks/sec)."""
    path = pathlib.Path(f"{CLICKS_WAV_PREFIX}-{mode}.wav")
    if path.is_file():
        return path

    mode_map = {
        "all": (1, 1, 1, 1),
        "fl-fc": (1, 0, 0, 0),
        "fl-fr": (1, 1, 0, 0),
        "fl-rl": (1, 0, 1, 0),
        "rl-rr": (0, 0, 1, 1),
    }
    mask = mode_map.get(mode, (1, 1, 1, 1))
    total = SR * duration_s
    interval = SR // 2
    click_len = int(SR * 0.018)
    click: List[int] = []
    for i in range(click_len):
        t = i / SR
        env = min(1.0, t / 0.0015) * math.exp(-t * 140.0)
        sig = 0.55 * env * (math.sin(2.0 * math.pi * 920.0 * t) + 0.45 * math.sin(2.0 * math.pi * 1840.0 * t))
        click.append(max(-32767, min(32767, int(sig * 30000))))

    buf = array.array("h", [0] * (total * 4))
    for start in range(int(0.2 * SR), total - click_len, interval):
        for i, val in enumerate(click):
            base = (start + i) * 4
            if mask[0]:
                buf[base] = val
            if mask[1]:
                buf[base + 1] = val
            if mask[2]:
                buf[base + 2] = val
            if mask[3]:
                buf[base + 3] = val

    tmp = path.with_suffix(".tmp.wav")
    with wave.open(str(tmp), "wb") as wf:
        wf.setnchannels(4)
        wf.setsampwidth(2)
        wf.setframerate(SR)
        wf.writeframes(buf.tobytes())
    tmp.replace(path)
    return path


def play_clicks(mode: str) -> int:
    stop_sync_audio()
    wav_path = ensure_clicks_wav(mode)
    nodes = find_pw_nodes()
    active_map = {
        "all": ("FL", "FR", "RL", "RR", "FC"),
        "fl-fc": ("FL", "FC"),
        "fl-fr": ("FL", "FR"),
        "fl-rl": ("FL", "RL"),
        "rl-rr": ("RL", "RR"),
    }
    active = active_map.get(mode, CHIRP_ORDER)
    state_file = runtime_dir() / "sync_clicks.json"
    child: subprocess.Popen[bytes] | None = None

    def cleanup(_sig=None, _frame=None) -> None:
        nonlocal child
        if child and child.poll() is None:
            try:
                child.terminate()
                child.wait(timeout=2)
            except Exception:
                child.kill()
        unmute_all_channels(find_pw_nodes())
        try:
            state_file.unlink()
        except OSError:
            pass
        if _sig is not None:
            sys.exit(0)

    signal.signal(signal.SIGTERM, cleanup)
    signal.signal(signal.SIGINT, cleanup)

    state_file.write_text(json.dumps({"pid": os.getpid(), "mode": mode, "started_at": time.time()}), encoding="utf-8")
    set_channel_mutes(nodes, active)
    try:
        child = subprocess.Popen(["pw-play", "--target=quad_sink", str(wav_path)])
        return child.wait()
    finally:
        cleanup()


def ensure_5chirp_wav() -> pathlib.Path:
    """Create the sample-locked 5.1s 4-channel WAV with FL double-chirp anchor + FR/RL/RR/FC."""
    if CHIRP_WAV.is_file():
        return CHIRP_WAV
    chirp = generate_chirp(SR)
    total_s = CHIRP_LEAD_S + CHIRP_OFFSETS_S["FC"] + 0.70
    total = int(round(total_s * SR))
    buf = array.array("h", [0] * (total * 4))

    events = [
        (CHIRP_LEAD_S + CHIRP_OFFSETS_S["FL"], (0,)),                         # FL anchor #1
        (CHIRP_LEAD_S + CHIRP_OFFSETS_S["FL"] + ANCHOR_PAIR_GAP_S, (0,)),     # FL anchor #2 (+300 ms)
        (CHIRP_LEAD_S + CHIRP_OFFSETS_S["FR"], (1,)),                         # FR
        (CHIRP_LEAD_S + CHIRP_OFFSETS_S["RL"], (2,)),                         # RL
        (CHIRP_LEAD_S + CHIRP_OFFSETS_S["RR"], (3,)),                         # RR
        (CHIRP_LEAD_S + CHIRP_OFFSETS_S["FC"], (0, 1)),                       # FC (FL+FR muted -> Boom 2 only)
    ]
    for t_s, ch_indices in events:
        start = int(round(t_s * SR))
        for i, sample in enumerate(chirp):
            val = max(-32767, min(32767, int(round(sample * 30000.0))))
            base = (start + i) * 4
            for ci in ch_indices:
                buf[base + ci] = val

    tmp = CHIRP_WAV.with_suffix(".tmp.wav")
    with wave.open(str(tmp), "wb") as wf:
        wf.setnchannels(4)
        wf.setsampwidth(2)
        wf.setframerate(SR)
        wf.writeframes(buf.tobytes())
    tmp.replace(CHIRP_WAV)
    return CHIRP_WAV


def play_5chirp_sequence() -> int:
    """Zero live delays, isolate FL/FR from FC, and play the sample-locked 5-chirp sequence."""
    stop_sync_audio()
    wav_path = ensure_5chirp_wav()
    nodes = find_pw_nodes()

    # Measure TRUE raw acoustic latency from a clean 0 ms delay baseline
    set_live_delays_zero(nodes)
    set_channel_mutes(nodes, ("FL", "FR", "RL", "RR"))

    def switch_to_fc() -> None:
        # Switch during the silent window after RR (3.30s + 0.40s lead = 3.70s) before FC (4.20s)
        time.sleep(CHIRP_LEAD_S + CHIRP_OFFSETS_S["RR"] + 0.45)
        set_channel_mutes(nodes, ("FC",))

    t = threading.Thread(target=switch_to_fc, daemon=True)
    t.start()
    try:
        rc = subprocess.run(["pw-play", "--target=quad_sink", str(wav_path)]).returncode
    finally:
        unmute_all_channels(nodes)
    return rc


def analyze_phone_recording(
    pcm_i16: bytes,
    sample_rate: int,
    active_channels: Sequence[str],
    _current_delays_ms: Dict[str, int] | None = None,
) -> Dict[str, Any]:
    """Cross-correlate a phone-mic 16-bit mono PCM recording against the FL double-chirp anchor + 5 speakers.

    Because play_5chirp_sequence() zeros live delays before probing, the detected relative offsets
    are direct raw acoustic arrival differences — immune to prior delay state!
    """
    raw = array.array("h")
    raw.frombytes(pcm_i16[: (len(pcm_i16) // 2) * 2])
    if len(raw) < int(sample_rate * 4.8):
        raise ValueError("Recording too short — keep the phone still for the full 6 seconds.")

    # Save debug copy on Linux/Pi so diagnostics can inspect real recordings if needed
    try:
        if pathlib.Path("/tmp").is_dir():
            with wave.open("/tmp/airplay-surround-last-sync.wav", "wb") as wf:
                wf.setnchannels(1)
                wf.setsampwidth(2)
                wf.setframerate(sample_rate)
                wf.writeframes(raw.tobytes())
    except Exception:
        pass

    mean_val = sum(raw) / len(raw)
    rec = [(s - mean_val) / 32768.0 for s in raw]
    chirp = generate_chirp(sample_rate=sample_rate)
    m = len(chirp)
    step = max(2, int(round(sample_rate / 12000.0)))  # ~4 at 48 kHz
    c_sub = chirp[::step]
    pair_gap_samples = int(round(ANCHOR_PAIR_GAP_S * sample_rate))

    def coarse_profile(start_idx: int, end_idx: int) -> Tuple[List[int], List[float]]:
        s0 = max(0, start_idx)
        s1 = min(len(rec) - m, end_idx)
        lags: List[int] = []
        vals: List[float] = []
        for lag in range(s0, s1, step):
            seg = rec[lag : lag + m : step]
            v = abs(sum(a * b for a, b in zip(seg, c_sub)))
            lags.append(lag)
            vals.append(v)
        return lags, vals

    def refine_peak(coarse_lag: int, s0: int, s1: int) -> Tuple[int, float]:
        f0 = max(s0, coarse_lag - step * 3)
        f1 = min(s1, coarse_lag + step * 3)
        best_lag = coarse_lag
        best_val = -1.0
        for lag in range(f0, f1 + 1):
            v = abs(sum(rec[lag + j] * chirp[j] for j in range(m)))
            if v > best_val:
                best_val = v
                best_lag = lag
        return best_lag, best_val

    # Step 1: Find the UNIQUE FL double-chirp anchor anywhere in 0.0 .. 2.4 s
    # Maximizes corr(t) * corr(t + 300ms) so single noises/taps can NEVER false-lock!
    max_anchor_end = min(len(rec) - m - pair_gap_samples - 1, int(2.40 * sample_rate))
    lags, vals = coarse_profile(0, max_anchor_end + pair_gap_samples)
    if len(vals) < 10:
        raise ValueError("Recording too short to locate calibration anchor.")

    gap_steps = int(round(pair_gap_samples / step))
    best_pair_score = -1.0
    best_i = 0
    for i in range(0, len(vals) - gap_steps):
        # Allow +/- 1 coarse step tolerance on the 300ms pair gap
        v2 = max(vals[i + gap_steps - 1 : i + gap_steps + 2])
        score = vals[i] * v2
        if score > best_pair_score:
            best_pair_score = score
            best_i = i

    sorted_vals = sorted(vals)
    noise_floor = max(sorted_vals[len(sorted_vals) // 2], 1e-9)
    anchor_lag, anchor_val = refine_peak(lags[best_i], 0, len(rec) - m)
    anchor2_lag, anchor2_val = refine_peak(anchor_lag + pair_gap_samples, 0, len(rec) - m)
    anchor_snr = min(anchor_val, anchor2_val) / (noise_floor * step)

    # Check actual coarse SNR too (same scale as noise_floor)
    anchor_coarse_snr = min(vals[best_i], vals[best_i + gap_steps]) / noise_floor
    if anchor_coarse_snr < 4.0:
        raise ValueError(
            "Could not hear the FL calibration chirps clearly. Pause music, set volume to ~45-60%, hold your phone at the sofa, and try again."
        )

    # Step 2: Locate each speaker within +/- 280 ms of its exact expected slot from anchor_lag
    half_win = int(0.280 * sample_rate)
    measured: Dict[str, Dict[str, Any]] = {}
    active_set = {c.upper() for c in active_channels}

    for ch in CHIRP_ORDER:
        if ch not in active_set:
            continue
        expected = anchor_lag + int(round(CHIRP_OFFSETS_S[ch] * sample_rate))
        if ch == "FL":
            lag = anchor_lag
            snr = anchor_coarse_snr
        else:
            w0 = max(0, expected - half_win)
            w1 = min(len(rec) - m, expected + half_win)
            wl, wv = coarse_profile(w0, w1)
            if not wv:
                measured[ch] = {"relative_ms": 0.0, "snr": 0.0, "detected": False}
                continue
            bi = max(range(len(wv)), key=lambda k: wv[k])
            sw = sorted(wv)
            w_med = max(sw[len(sw) // 2], 1e-9)
            snr = wv[bi] / w_med
            lag, _ = refine_peak(wl[bi], w0, w1)
        rel_ms = (lag - expected) * 1000.0 / sample_rate
        measured[ch] = {
            "relative_ms": round(rel_ms, 1),
            "snr": round(snr, 1),
            "detected": snr >= 4.0 and abs(rel_ms) <= 240.0,
        }

    detected_chs = [ch for ch, info in measured.items() if info["detected"]]
    if len(detected_chs) < 2:
        raise ValueError(
            f"Only heard {len(detected_chs)} speaker(s) clearly (pause music, keep room quiet, set volume ~50% and retry)."
        )

    # Step 3: Align all detected speakers to the slowest raw acoustic arrival (min delay = 0 ms)
    arrivals = {ch: measured[ch]["relative_ms"] for ch in detected_chs}
    slowest = max(arrivals.values())
    spread = round(slowest - min(arrivals.values()), 1)
    if spread > 230.0:
        raise ValueError(
            f"Measured spread ({spread} ms) looks noisy — pause any playing music and retry from the sofa."
        )

    new_delays = {ch: max(0, min(240, int(round(slowest - arrivals[ch])))) for ch in detected_chs}
    min_d = min(new_delays.values())
    for ch in new_delays:
        new_delays[ch] -= min_d

    result = {
        "ok": True,
        "anchor_s": round(anchor_lag / sample_rate, 3),
        "anchor_pair_err_ms": round(((anchor2_lag - anchor_lag) - pair_gap_samples) * 1000.0 / sample_rate, 2),
        "measured": measured,
        "new_delays_ms": new_delays,
        "spread_before_ms": spread,
        "detected_count": len(detected_chs),
    }
    try:
        if pathlib.Path("/tmp").is_dir():
            pathlib.Path("/tmp/airplay-surround-last-sync.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    except Exception:
        pass
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description="Live sync clicks & 5-chirp acoustic calibration tool")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--clicks", choices=["all", "fl-fc", "fl-fr", "fl-rl", "rl-rr"], help="Play rhythmic sync clicks")
    group.add_argument("--stop", action="store_true", help="Stop active sync clicks and unmute all speakers")
    group.add_argument("--chirp", action="store_true", help="Play 5-speaker acoustic calibration chirps")
    group.add_argument("--ensure-wavs", action="store_true", help="Pre-generate cached probe WAV")
    args = parser.parse_args()

    if args.ensure_wavs:
        ensure_5chirp_wav()
        return 0
    if args.stop:
        stop_sync_audio()
        return 0
    if args.clicks:
        return play_clicks(args.clicks)
    return play_5chirp_sequence()


if __name__ == "__main__":
    raise SystemExit(main())
