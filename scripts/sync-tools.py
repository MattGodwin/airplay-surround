#!/usr/bin/env python3
"""Live sync calibration tools for airplay-surround:
  1. Live rhythmic sync clicks (All 5, FL+FC, FL+FR, FL+RL, RL+RR) for instant ear-tuning.
  2. Sample-locked 5-speaker acoustic chirp probe with a unique FL double-chirp anchor
     (300 ms apart) so background noise or startup latency can NEVER cause false lock.
  3. Zero-dependency matched-filter cross-correlation analyzer for phone-mic recordings.

Hardening guarantees:
  - Strictly routes through quad_sink so probe/clicks NEVER exceed Master Volume.
  - Temporarily zeroes live delays & flattens trims to 0 dB (<= 1.0) during the 5.5 s probe,
    then ALWAYS restores previous live delays, trims, and unmutes in `finally` (C1).
  - Refuses partial delay updates if ANY active speaker is missed (C2 — never mixes references!).
  - Serializes with flock & cleanly stops running click tracks before probing (M3).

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
import re
import signal
import subprocess
import sys
import threading
import time
import wave
from typing import Any, Dict, List, Sequence, Tuple

try:
    import fcntl
except ImportError:
    fcntl = None  # Windows unit tests

SR = 48000
CHIRP_DURATION_S = 0.080
CHIRP_F0 = 700.0
CHIRP_F1 = 3600.0
WAKE_FREQ_HZ = 220.0
# Exact sample-locked timeline inside the single 5.45s probe WAV:
#   0.00..0.60s: soft 220 Hz wake-up hum on all channels (wakes sleeping KALLSUP Class-D amps!)
#                + continuous subtle 220 Hz keepalive bed (stripped by 550 Hz HPF before analysis)
#   0.65s: FL anchor #1  \  Unique 300.0 ms double-chirp lock!
#   0.95s: FL anchor #2  /  (No tap or noise spike can falsely match this!)
#   1.75s: FR            (+1.100 s from anchor #1)
#   2.65s: RL            (+2.000 s from anchor #1)
#   3.55s: RR            (+2.900 s from anchor #1)
#   3.95s: FL/FR/RL/RR muted, FC unmuted; 4.10..4.65s (550 ms) soft 220 Hz wake-up hum wakes Boom 2
#   4.75s: FC (Boom 2)   (+4.100 s from anchor #1)
ANCHOR_PAIR_GAP_S = 0.300
CHIRP_OFFSETS_S = {
    "FL": 0.000,
    "FR": 1.100,
    "RL": 2.000,
    "RR": 2.900,
    "FC": 4.100,
}
CHIRP_LEAD_S = 0.650
CHIRP_ORDER = ("FL", "FR", "RL", "RR", "FC")

CLICKS_WAV_PREFIX = pathlib.Path("/tmp/airplay-surround-clicks")
CHIRP_WAV = pathlib.Path("/tmp/airplay-surround-5chirp-v4.wav")
REPO_DIR = pathlib.Path(__file__).resolve().parent.parent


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
    amplitude: float = 0.85,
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
    """Map PipeWire node.name -> node id for loopback mutes and unified live delay/gain controls."""
    try:
        out = subprocess.check_output(["pw-dump", "Node"], text=True, stderr=subprocess.DEVNULL, timeout=3)
        objs = json.loads(out)
    except Exception:
        return {}
    mapping: Dict[str, int] = {}
    for o in objs:
        props = (o.get("info") or {}).get("props") or {}
        name = props.get("node.name", "")
        if name.startswith("quad_loopback_") or name in ("quad_fc_in", "quad_sink"):
            mapping[name] = int(o["id"])
    return mapping


def set_channel_mutes(nodes: Dict[str, int], active_channels: Sequence[str]) -> None:
    active_set = {c.upper() for c in active_channels}
    procs: List[subprocess.Popen[bytes]] = []
    for ch in CHIRP_ORDER:
        nid = nodes.get(f"quad_loopback_{ch.lower()}.out")
        if nid is not None:
            mute = "0" if ch in active_set else "1"
            procs.append(
                subprocess.Popen(["wpctl", "set-mute", str(nid), mute], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            )
    for p in procs:
        p.wait()


def snapshot_filter_params(nodes: Dict[str, int]) -> Dict[int, Tuple[float, float]]:
    """Read current (gain, delay_s) on all 5 unified quad_loopback_{ch}.in filter-chains."""
    saved: Dict[int, Tuple[float, float]] = {}
    for ch in CHIRP_ORDER:
        nid = nodes.get(f"quad_loopback_{ch.lower()}.in")
        if nid is None:
            continue
        gain_v = 1.0
        dly_v = 0.0
        try:
            out = subprocess.check_output(["pw-cli", "e", str(nid), "Props"], text=True, stderr=subprocess.DEVNULL, timeout=2)
            mg = re.search(r'"gain:Gain 1"\s+Float\s+([0-9.eE+-]+)', out)
            md = re.search(r'"dly:Delay \(s\)"\s+Float\s+([0-9.eE+-]+)', out)
            if mg:
                gain_v = float(mg.group(1))
            if md:
                dly_v = float(md.group(1))
        except Exception:
            pass
        saved[nid] = (gain_v, dly_v)
    return saved


def set_filter_params(param_map: Dict[int, Tuple[float, float]]) -> None:
    """Atomically set (gain, delay_s) across filter-chain nodes in parallel via pw-cli."""
    procs: List[subprocess.Popen[bytes]] = []
    for nid, (gain_v, dly_v) in param_map.items():
        g = max(0.0, min(1.0, float(gain_v)))
        d = max(0.0, min(0.25, float(dly_v)))
        procs.append(
            subprocess.Popen(
                [
                    "pw-cli", "s", str(nid), "Props",
                    f'{{ params = [ "gain:Gain 1" {g:.5f} "dly:Delay (s)" {d:.4f} ] }}',
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        )
    for p in procs:
        p.wait()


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
                # Wait briefly so the old click process's cleanup finishes BEFORE we touch mutes
                for _ in range(15):
                    try:
                        os.kill(pid, 0)
                        time.sleep(0.04)
                    except OSError:
                        break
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
        child = subprocess.Popen(["pw-play", "--target=quad_sink", "--channel-map=FL,FR,RL,RR", str(wav_path)])
        return child.wait()
    finally:
        cleanup()


def ensure_5chirp_wav() -> pathlib.Path:
    """Create the sample-locked 5.45s 4-channel WAV with amp wake-up hum + FL double-chirp + FR/RL/RR/FC."""
    if CHIRP_WAV.is_file():
        return CHIRP_WAV
    chirp = generate_chirp(SR, amplitude=0.85)
    total_s = CHIRP_LEAD_S + CHIRP_OFFSETS_S["FC"] + 0.70  # 5.45s
    total = int(round(total_s * SR))
    buf = array.array("h", [0] * (total * 4))

    # Continuous low-level 220 Hz keepalive bed + 0.60s initial wake-up hum + 0.55s FC wake-up hum
    # Keeps sleeping KALLSUP & Boom 2 Class-D amps 100% awake so zero chirps are swallowed;
    # completely removed by the 550 Hz Butterworth HPF in analyze_phone_recording().
    fc_wake_start = CHIRP_LEAD_S + CHIRP_OFFSETS_S["RR"] + 0.55  # 4.10s
    fc_wake_end = CHIRP_LEAD_S + CHIRP_OFFSETS_S["FC"] - 0.10    # 4.65s
    fade_end = total_s - 0.10
    two_pi_f = 2.0 * math.pi * WAKE_FREQ_HZ / SR
    for i in range(total):
        t = i / SR
        if t < 0.60:
            env = min(1.0, t / 0.04) * min(1.0, (0.60 - t) / 0.04)
            amp = 0.04 + 0.12 * env
        elif t < fade_end:
            amp = 0.04
        else:
            amp = 0.04 * max(0.0, (total_s - t) / 0.10)

        fc_boost = 0.0
        if fc_wake_start <= t <= fc_wake_end:
            fenv = min(1.0, (t - fc_wake_start) / 0.04) * min(1.0, (fc_wake_end - t) / 0.04)
            fc_boost = 0.14 * fenv

        s_base = int(round(amp * 30000.0 * math.sin(two_pi_f * i)))
        s_front = int(round((amp + fc_boost) * 30000.0 * math.sin(two_pi_f * i)))
        base = i * 4
        buf[base] = s_front
        buf[base + 1] = s_front
        buf[base + 2] = s_base
        buf[base + 3] = s_base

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
            add = int(round(sample * 30000.0))
            base = (start + i) * 4
            for ci in ch_indices:
                buf[base + ci] = max(-32767, min(32767, buf[base + ci] + add))

    tmp = CHIRP_WAV.with_suffix(".tmp.wav")
    with wave.open(str(tmp), "wb") as wf:
        wf.setnchannels(4)
        wf.setsampwidth(2)
        wf.setframerate(SR)
        wf.writeframes(buf.tobytes())
    tmp.replace(CHIRP_WAV)
    return CHIRP_WAV


def play_5chirp_sequence() -> int:
    """Zero live delays & flatten trims to 0 dB (strictly <= Master Volume), play 5-chirp probe,
    and ALWAYS restore prior live delays, trims, and mutes in `finally` (C1)."""
    lock_path = runtime_dir() / "sync.lock"
    lock_fd = open(lock_path, "w")
    if fcntl is not None:
        fcntl.flock(lock_fd.fileno(), fcntl.LOCK_EX)

    try:
        stop_sync_audio()
        wav_path = ensure_5chirp_wav()
        nodes = find_pw_nodes()
        saved_params = snapshot_filter_params(nodes)

        # Snapshot Boom 2 fc_out_mix Gain 2 so Auto-Sync can hear FC chirps even in sub_only mode, then restore!
        fc_in_id = nodes.get("quad_fc_in")
        saved_fc_ctr: float | None = None
        if fc_in_id is not None:
            try:
                out = subprocess.check_output(["pw-cli", "e", str(fc_in_id), "Props"], text=True, stderr=subprocess.DEVNULL, timeout=2)
                m_fc = re.search(r'"fc_out_mix:Gain 2"\s+Float\s+([0-9.eE+-]+)', out)
                if m_fc:
                    saved_fc_ctr = float(m_fc.group(1))
                    if saved_fc_ctr < 0.35:
                        subprocess.run(
                            ["pw-cli", "s", str(fc_in_id), "Props", '{ params = [ "fc_out_mix:Gain 2" 0.45 ] }'],
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL,
                        )
            except Exception:
                pass

        # Measure TRUE raw acoustic latency from a clean 0 ms delay / 0 dB trim baseline.
        # Audio routes strictly through quad_sink so it NEVER exceeds the user's Master Volume.
        set_filter_params({nid: (1.0, 0.0) for nid in saved_params})
        set_channel_mutes(nodes, ("FL", "FR", "RL", "RR"))

        proc = subprocess.Popen(
            ["pw-play", "--target=quad_sink", "--channel-map=FL,FR,RL,RR", str(wav_path)]
        )

        # Start mute switch timer AFTER pw-play has spawned so RR is never clipped!
        # Switch at 3.95s (320 ms after RR ends, 150 ms before FC's 550 ms wake-up hum at 4.10s).
        switch_cancel = threading.Event()

        def switch_to_fc() -> None:
            if not switch_cancel.wait(CHIRP_LEAD_S + CHIRP_OFFSETS_S["RR"] + 0.40):
                set_channel_mutes(nodes, ("FC",))

        t = threading.Thread(target=switch_to_fc, daemon=True)
        t.start()
        try:
            rc = proc.wait()
        finally:
            switch_cancel.set()
            t.join(timeout=1.0)
            # C1: ALWAYS restore prior live delays, trims, and Boom 2 center gain right after probe finishes!
            if saved_params:
                set_filter_params(saved_params)
            if fc_in_id is not None and saved_fc_ctr is not None:
                subprocess.run(
                    ["pw-cli", "s", str(fc_in_id), "Props", f'{{ params = [ "fc_out_mix:Gain 2" {saved_fc_ctr:.5f} ] }}'],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            unmute_all_channels(nodes)
        return rc
    finally:
        if fcntl is not None:
            fcntl.flock(lock_fd.fileno(), fcntl.LOCK_UN)
        lock_fd.close()


def highpass_filter(samples: Sequence[float], sample_rate: int, cutoff_hz: float = 550.0) -> List[float]:
    """2-pole Butterworth high-pass filter to strip 220 Hz wake-up hum and low-frequency room rumble."""
    w0 = 2.0 * math.pi * cutoff_hz / sample_rate
    cos_w = math.cos(w0)
    alpha = math.sin(w0) / math.sqrt(2.0)
    a0 = 1.0 + alpha
    b0 = (1.0 + cos_w) * 0.5 / a0
    b1 = -(1.0 + cos_w) / a0
    b2 = b0
    a1 = -2.0 * cos_w / a0
    a2 = (1.0 - alpha) / a0

    out: List[float] = [0.0] * len(samples)
    x1 = x2 = y1 = y2 = 0.0
    for i, x0 in enumerate(samples):
        y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        out[i] = y0
        x2, x1 = x1, x0
        y2, y1 = y1, y0
    return out


def analyze_phone_recording(
    pcm_i16: bytes,
    sample_rate: int,
    active_channels: Sequence[str],
    _current_delays_ms: Dict[str, int] | None = None,
) -> Dict[str, Any]:
    """Cross-correlate a phone-mic 16-bit mono PCM recording against the FL double-chirp anchor + 5 speakers.

    Requires ALL active speakers to be detected cleanly (C2) so delays are never mixed across
    different reference baselines.
    """
    raw = array.array("h")
    raw.frombytes(pcm_i16[: (len(pcm_i16) // 2) * 2])
    if len(raw) < int(sample_rate * 5.8):
        raise ValueError("Recording too short — keep the phone still for the full 8 seconds.")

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
    rec_raw = [(s - mean_val) / 32768.0 for s in raw]
    # Strip the 220 Hz wake-up bed and low-frequency room rumble before correlation
    rec = highpass_filter(rec_raw, sample_rate, cutoff_hz=550.0)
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

    def write_debug(payload: Dict[str, Any]) -> None:
        try:
            if pathlib.Path("/tmp").is_dir():
                pathlib.Path("/tmp/airplay-surround-last-sync.json").write_text(
                    json.dumps(payload, indent=2), encoding="utf-8"
                )
        except Exception:
            pass

    # Step 1: Find the UNIQUE FL double-chirp anchor anywhere in 0.0 .. 3.2 s
    max_anchor_end = min(len(rec) - m - pair_gap_samples - 1, int(3.20 * sample_rate))
    lags, vals = coarse_profile(0, max_anchor_end + pair_gap_samples)
    if len(vals) < 10:
        raise ValueError("Recording too short to locate calibration anchor.")

    gap_steps = int(round(pair_gap_samples / step))
    best_pair_score = -1.0
    best_i = 0
    for i in range(0, len(vals) - gap_steps):
        v2 = max(vals[i + gap_steps - 1 : i + gap_steps + 2])
        score = vals[i] * v2
        if score > best_pair_score:
            best_pair_score = score
            best_i = i

    sorted_vals = sorted(vals)
    noise_floor = max(sorted_vals[len(sorted_vals) // 2], 1e-6)
    anchor_lag, anchor_val = refine_peak(lags[best_i], 0, len(rec) - m)
    anchor2_lag, anchor2_val = refine_peak(anchor_lag + pair_gap_samples, 0, len(rec) - m)
    anchor_pair_err_ms = round(((anchor2_lag - anchor_lag) - pair_gap_samples) * 1000.0 / sample_rate, 2)

    anchor_coarse_min = min(vals[best_i], max(vals[best_i + gap_steps - 1 : best_i + gap_steps + 2]))
    anchor_coarse_snr = anchor_coarse_min / noise_floor
    anchor_ref_peak = max(anchor_val, anchor2_val, 1e-6)
    if anchor_coarse_snr < 4.5 or anchor_ref_peak < 0.015 or abs(anchor_pair_err_ms) > 18.0:
        write_debug({
            "ok": False,
            "stage": "anchor",
            "anchor_s": round(anchor_lag / sample_rate, 3),
            "anchor_pair_err_ms": anchor_pair_err_ms,
            "anchor_coarse_snr": round(anchor_coarse_snr, 2),
            "anchor_val": round(anchor_val, 4),
            "anchor2_val": round(anchor2_val, 4),
        })
        raise ValueError(
            "Could not hear the FL double-chirp clearly. Pause music, keep Master Volume around 40-60%, hold phone at the sofa, and retry."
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
            pk_val = anchor_val
            snr = anchor_coarse_snr
        else:
            w0 = max(0, expected - half_win)
            w1 = min(len(rec) - m, expected + half_win)
            wl, wv = coarse_profile(w0, w1)
            if not wv:
                measured[ch] = {"relative_ms": 0.0, "snr": 0.0, "level_ratio": 0.0, "detected": False}
                continue
            bi = max(range(len(wv)), key=lambda k: wv[k])
            sw = sorted(wv)
            w_med = max(sw[len(sw) // 2], noise_floor, 1e-6)
            snr = wv[bi] / w_med
            lag, pk_val = refine_peak(wl[bi], w0, w1)
        rel_ms = (lag - expected) * 1000.0 / sample_rate
        level_ratio = pk_val / anchor_ref_peak
        detected = (snr >= 4.5) and (level_ratio >= 0.06) and (abs(rel_ms) <= 240.0)
        measured[ch] = {
            "relative_ms": round(rel_ms, 1),
            "snr": round(snr, 1),
            "level_ratio": round(level_ratio, 3),
            "detected": detected,
        }

    detected_chs = [ch for ch, info in measured.items() if info["detected"]]
    missed_chs = [ch for ch, info in measured.items() if not info["detected"]]

    # C2: Refuse partial apply when ANY active speaker was missed (never mix old & new references!)
    if missed_chs or len(detected_chs) < 2:
        write_debug({
            "ok": False,
            "stage": "partial",
            "anchor_s": round(anchor_lag / sample_rate, 3),
            "anchor_pair_err_ms": anchor_pair_err_ms,
            "measured": measured,
            "detected": detected_chs,
            "missed": missed_chs,
        })
        heard_txt = ", ".join(detected_chs) or "none"
        missed_txt = ", ".join(missed_chs) or "unknown"
        raise ValueError(
            f"Heard {heard_txt} but missed {missed_txt} — previous delays kept unchanged. Check that {missed_txt} is powered on, keep room quiet, and tap Retry."
        )

    # Step 3: Align all detected speakers to the slowest raw acoustic arrival (min delay = 0 ms)
    arrivals = {ch: measured[ch]["relative_ms"] for ch in detected_chs}
    slowest = max(arrivals.values())
    spread = round(slowest - min(arrivals.values()), 1)
    if spread > 230.0:
        write_debug({
            "ok": False,
            "stage": "spread",
            "anchor_s": round(anchor_lag / sample_rate, 3),
            "measured": measured,
            "spread_before_ms": spread,
        })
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
        "anchor_pair_err_ms": anchor_pair_err_ms,
        "measured": measured,
        "new_delays_ms": new_delays,
        "spread_before_ms": spread,
        "detected_count": len(detected_chs),
        "missed": [],
    }
    write_debug(result)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description="Live sync clicks & 5-chirp acoustic calibration tool")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--clicks", choices=["all", "fl-fc", "fl-fr", "fl-rl", "rl-rr"], help="Play rhythmic sync clicks")
    group.add_argument("--stop", action="store_true", help="Stop active sync clicks and unmute all speakers")
    group.add_argument("--chirp", action="store_true", help="Play 5-speaker acoustic calibration chirps")
    group.add_argument("--ensure-wavs", action="store_true", help="Pre-generate cached probe WAV")
    group.add_argument("--analyze-json", metavar="FILE", help="Analyze base64 PCM JSON request file in a subprocess")
    args = parser.parse_args()

    if args.ensure_wavs:
        ensure_5chirp_wav()
        return 0
    if args.stop:
        stop_sync_audio()
        return 0
    if args.clicks:
        return play_clicks(args.clicks)
    if args.analyze_json:
        import base64
        req = json.loads(pathlib.Path(args.analyze_json).read_text(encoding="utf-8"))
        pcm = base64.b64decode(req["pcm_b64"])
        res = analyze_phone_recording(pcm, int(req["sample_rate"]), req["active_channels"], req.get("current_delays"))
        print(json.dumps(res))
        return 0
    return play_5chirp_sequence()


if __name__ == "__main__":
    raise SystemExit(main())
