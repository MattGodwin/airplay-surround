#!/usr/bin/env python3
"""Live sync calibration tools for airplay-surround:
  1. Live rhythmic sync clicks (All 5, FL+FC, FL+FR, FL+RL, RL+RR) for instant ear-tuning.
  2. Sample-locked 5-speaker acoustic chirp probe (FL, FR, RL, RR, FC) for phone-mic auto-sync.
  3. Zero-dependency matched-filter cross-correlation analyzer for phone-mic recordings.

Usage:
  sync-tools.py --clicks all|fl-fc|fl-fr|fl-rl|rl-rr
  sync-tools.py --stop
  sync-tools.py --chirp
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
CHIRP_DURATION_S = 0.045
CHIRP_F0 = 500.0
CHIRP_F1 = 3800.0
CHIRP_STEP_S = 0.900
CHIRP_LEAD_S = 0.450
CHIRP_ORDER = ("FL", "FR", "RL", "RR", "FC")

CLICKS_WAV_PREFIX = pathlib.Path("/tmp/airplay-surround-clicks")
CHIRP_WAV = pathlib.Path("/tmp/airplay-surround-5chirp.wav")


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
    amplitude: float = 0.65,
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


def find_pw_node_ids() -> Dict[str, int]:
    """Map PipeWire node.name -> node id for loopback mute control."""
    try:
        out = subprocess.check_output(["pw-dump", "Node"], text=True, stderr=subprocess.DEVNULL, timeout=3)
        objs = json.loads(out)
    except Exception:
        return {}
    mapping: Dict[str, int] = {}
    for o in objs:
        props = (o.get("info") or {}).get("props") or {}
        name = props.get("node.name", "")
        if name.startswith("quad_loopback_") and name.endswith(".out"):
            mapping[name] = int(o["id"])
    return mapping


def set_channel_mutes(nodes: Dict[str, int], active_channels: Sequence[str]) -> None:
    active_set = {c.upper() for c in active_channels}
    for ch in CHIRP_ORDER:
        nid = nodes.get(f"quad_loopback_{ch.lower()}.out")
        if nid is not None:
            mute = "0" if ch in active_set else "1"
            subprocess.run(["wpctl", "set-mute", str(nid), mute], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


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
    unmute_all_channels(find_pw_node_ids())


def ensure_clicks_wav(mode: str, duration_s: int = 30) -> pathlib.Path:
    """Create a 4-channel 48 kHz rhythmic woodblock click track (2 clicks/sec)."""
    path = pathlib.Path(f"{CLICKS_WAV_PREFIX}-{mode}.wav")
    if path.is_file():
        return path

    # Channels enabled in 4.0 quad_sink (FL=0, FR=1, RL=2, RR=3)
    mode_map = {
        "all": (1, 1, 1, 1),
        "fl-fc": (1, 0, 0, 0),  # FL drives both FL and FC (via quad_fc_in FL+FR sum)
        "fl-fr": (1, 1, 0, 0),
        "fl-rl": (1, 0, 1, 0),
        "rl-rr": (0, 0, 1, 1),
    }
    mask = mode_map.get(mode, (1, 1, 1, 1))
    total = SR * duration_s
    interval = SR // 2  # every 500 ms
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
    nodes = find_pw_node_ids()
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
        unmute_all_channels(find_pw_node_ids())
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
    """Create a sample-locked 5.1s 4-channel WAV with 5 chirps spaced 0.900 s apart:
      0: 0.45s FL   | 1: 1.35s FR | 2: 2.25s RL | 3: 3.15s RR | 4: 4.05s FL+FR (isolated to FC!)
    """
    if CHIRP_WAV.is_file():
        return CHIRP_WAV
    chirp = generate_chirp(SR)
    total_s = CHIRP_LEAD_S + 5 * CHIRP_STEP_S + 0.45
    total = int(round(total_s * SR))
    buf = array.array("h", [0] * (total * 4))
    slots = [
        (0, (0,)),      # FL
        (1, (1,)),      # FR
        (2, (2,)),      # RL
        (3, (3,)),      # RR
        (4, (0, 1)),    # FC (summed from FL+FR while FL/FR loopbacks are muted)
    ]
    for idx, ch_indices in slots:
        start = int(round((CHIRP_LEAD_S + idx * CHIRP_STEP_S) * SR))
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
    """Play the 5-chirp sequence to quad_sink with clean mute isolation between FL/FR and FC."""
    stop_sync_audio()
    wav_path = ensure_5chirp_wav()
    nodes = find_pw_node_ids()

    # Phase 1 (0..3.65s): mute FC so FL/FR chirps never bleed into Boom 2
    set_channel_mutes(nodes, ("FL", "FR", "RL", "RR"))

    def switch_to_fc() -> None:
        # Switch during the silent 0.40 s window between RR (3.15s) and FC (4.05s)
        time.sleep(3.65)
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
    current_delays_ms: Dict[str, int],
) -> Dict[str, Any]:
    """Cross-correlate a phone-mic 16-bit mono PCM recording against the 5-chirp probe.

    Because the 5 chirps are emitted at exact 0.900 s intervals inside one WAV file, the
    difference between each speaker's detected peak and its nominal slot (idx * 0.900 s)
    gives its exact relative acoustic arrival latency to +/-0.3 ms without needing clock
    synchronization between the iPhone and the Raspberry Pi!
    """
    raw = array.array("h")
    raw.frombytes(pcm_i16[: (len(pcm_i16) // 2) * 2])
    if len(raw) < int(sample_rate * 4.5):
        raise ValueError("Recording too short — keep the phone still for the full 5.5 seconds.")

    # Remove DC offset and normalize
    mean_val = sum(raw) / len(raw)
    rec = [(s - mean_val) / 32768.0 for s in raw]
    chirp = generate_chirp(sample_rate=sample_rate)
    m = len(chirp)
    step = max(2, int(round(sample_rate / 12000.0)))  # ~4 at 48 kHz -> fast coarse search
    c_sub = chirp[::step]
    slot_samples = int(round(CHIRP_STEP_S * sample_rate))

    def search_window(start_idx: int, end_idx: int) -> Tuple[int, float, float]:
        s0 = max(0, start_idx)
        s1 = min(len(rec) - m, end_idx)
        if s1 <= s0:
            return s0, 0.0, 0.0
        best_lag = s0
        best_val = -1.0
        vals: List[float] = []
        for lag in range(s0, s1, step):
            seg = rec[lag : lag + m : step]
            v = abs(sum(a * b for a, b in zip(seg, c_sub)))
            vals.append(v)
            if v > best_val:
                best_val = v
                best_lag = lag
        # Fine sample-level refinement around coarse peak
        f0 = max(s0, best_lag - step * 3)
        f1 = min(s1, best_lag + step * 3)
        fine_lag = best_lag
        fine_val = -1.0
        for lag in range(f0, f1 + 1):
            v = abs(sum(rec[lag + j] * chirp[j] for j in range(m)))
            if v > fine_val:
                fine_val = v
                fine_lag = lag
        vals.sort()
        median = vals[len(vals) // 2] if vals else 1e-9
        snr = fine_val / max(median, 1e-9)
        return fine_lag, fine_val, snr

    # Step 1: Locate anchor chirp (slot 0 = FL) anywhere in the first 1.6 s of recording
    # (accounts for network round-trip + iPhone mic start latency + BT latency!)
    anchor_lag, _, anchor_snr = search_window(0, int(1.60 * sample_rate))
    if anchor_snr < 3.0:
        raise ValueError(
            "Could not hear the calibration chirps clearly. Turn volume up slightly (~40-55%), hold your phone at the listening spot, and try again."
        )

    # Step 2: Search +/- 320 ms around each expected slot (anchor + idx * 0.900 s)
    half_win = int(0.320 * sample_rate)
    measured: Dict[str, Dict[str, Any]] = {}
    active_set = {c.upper() for c in active_channels}

    for idx, ch in enumerate(CHIRP_ORDER):
        if ch not in active_set:
            continue
        expected = anchor_lag + idx * slot_samples
        if idx == 0:
            lag, snr = anchor_lag, anchor_snr
        else:
            lag, _, snr = search_window(expected - half_win, expected + half_win)
        rel_ms = (lag - expected) * 1000.0 / sample_rate
        measured[ch] = {
            "relative_ms": round(rel_ms, 1),
            "snr": round(snr, 1),
            "detected": snr >= 3.0,
        }

    detected_chs = [ch for ch, info in measured.items() if info["detected"]]
    if len(detected_chs) < 2:
        raise ValueError("Detected fewer than 2 speakers. Raise volume slightly and ensure all speakers are powered on.")

    # Step 3: Compute new target delays aligning all detected speakers to the slowest arrival
    # Arrival time already includes current_delays_ms[ch], so:
    #   base_acoustic_latency[ch] = relative_ms[ch] - current_delays_ms[ch]
    #   new_delay[ch] = max(base) - base[ch]  (so all arrive simultaneously, with min delay = 0!)
    base_lat = {
        ch: measured[ch]["relative_ms"] - float(current_delays_ms.get(ch, 0))
        for ch in detected_chs
    }
    slowest = max(base_lat.values())
    new_delays: Dict[str, int] = {}
    for ch in detected_chs:
        d = int(round(slowest - base_lat[ch]))
        new_delays[ch] = max(0, min(250, d))

    # Normalize so the slowest speaker sits at 0 ms
    min_d = min(new_delays.values()) if new_delays else 0
    for ch in new_delays:
        new_delays[ch] = max(0, min(250, new_delays[ch] - min_d))

    # Report spread before & after
    spread_before = round(max(measured[ch]["relative_ms"] for ch in detected_chs) - min(measured[ch]["relative_ms"] for ch in detected_chs), 1)
    return {
        "ok": True,
        "measured": measured,
        "new_delays_ms": new_delays,
        "spread_before_ms": spread_before,
        "detected_count": len(detected_chs),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Live sync clicks & 5-chirp acoustic calibration tool")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--clicks", choices=["all", "fl-fc", "fl-fr", "fl-rl", "rl-rr"], help="Play rhythmic sync clicks")
    group.add_argument("--stop", action="store_true", help="Stop active sync clicks and unmute all speakers")
    group.add_argument("--chirp", action="store_true", help="Play 5-speaker acoustic calibration chirps")
    args = parser.parse_args()

    if args.stop:
        stop_sync_audio()
        return 0
    if args.clicks:
        return play_clicks(args.clicks)
    return play_5chirp_sequence()


if __name__ == "__main__":
    raise SystemExit(main())
