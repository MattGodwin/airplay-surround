#!/usr/bin/env python3
"""Stage 4: Acoustic speaker latency & level calibration using a USB microphone.

Generates a short logarithmic chirp (500 Hz -> 4000 Hz, 40 ms) on each individual
quad_sink channel (FL, FR, RL, RR), records simultaneously via the USB microphone,
and uses normalized cross-correlation (stdlib-only, zero pip dependencies) to find:
  - End-to-end delay of each speaker (ms)
  - Per-speaker alignment delays (aligning all 4 speakers to the slowest)
  - Relative acoustic level trim (dB) referenced to the mean front level
  - Recommended AirPlay 2 lip-sync offset (negative of aligned Bluetooth delay)

Usage:
  python3 scripts/calibrate-mic.py --list-mics
  python3 scripts/calibrate-mic.py [--mic-device plughw:1,0] [--repeats 3] [--apply]
"""

from __future__ import annotations

import argparse
import array
import json
import math
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import wave
from typing import Dict, List, Sequence, Tuple

CHANNELS = ("FL", "FR", "RL", "RR")
SAMPLE_RATE = 48000


def generate_chirp(
    sample_rate: int = SAMPLE_RATE,
    duration_s: float = 0.040,
    f0: float = 500.0,
    f1: float = 4000.0,
    amplitude: float = 0.75,
) -> List[float]:
    """Generate a Hann-windowed log-sine chirp for sharp cross-correlation peaks."""
    n = int(sample_rate * duration_s)
    k = math.log(f1 / f0) / duration_s
    out: List[float] = []
    for i in range(n):
        t = i / sample_rate
        win = 0.5 * (1.0 - math.cos(2.0 * math.pi * i / max(1, n - 1)))
        phase = 2.0 * math.pi * f0 * (math.exp(k * t) - 1.0) / k
        out.append(amplitude * win * math.sin(phase))
    return out


def write_quad_probe_wav(
    path: pathlib.Path,
    channel_index: int,
    chirp: Sequence[float],
    lead_in_s: float = 0.30,
    tail_s: float = 0.80,
    sample_rate: int = SAMPLE_RATE,
) -> int:
    """Write a 4-channel 16-bit PCM WAV with chirp placed in `channel_index` after `lead_in_s`."""
    lead_samples = int(lead_in_s * sample_rate)
    tail_samples = int(tail_s * sample_rate)
    total_frames = lead_samples + len(chirp) + tail_samples
    buf = array.array("h", [0] * (total_frames * 4))
    for i, sample in enumerate(chirp):
        val = max(-32767, min(32767, int(round(sample * 32767.0))))
        buf[(lead_samples + i) * 4 + channel_index] = val

    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(4)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(buf.tobytes())
    return lead_samples


def read_mono_wav(path: pathlib.Path) -> Tuple[int, List[float]]:
    """Read a 16-bit PCM WAV (mono or multi-channel, taking ch 0) into normalized floats."""
    with wave.open(str(path), "rb") as wf:
        sr = wf.getframerate()
        nch = wf.getnchannels()
        sw = wf.getsampwidth()
        if sw != 2:
            raise ValueError(f"Expected 16-bit WAV, got {sw * 8}-bit")
        raw = array.array("h")
        raw.frombytes(wf.readframes(wf.getnframes()))
    if nch == 1:
        return sr, [s / 32768.0 for s in raw]
    return sr, [raw[i] / 32768.0 for i in range(0, len(raw), nch)]


def detect_chirp_arrival(
    recorded: Sequence[float],
    chirp: Sequence[float],
    lead_samples: int,
    sample_rate: int = SAMPLE_RATE,
    min_delay_ms: float = 5.0,
    max_delay_ms: float = 600.0,
) -> Tuple[float, float, float]:
    """Cross-correlate `recorded` with `chirp` to find delay_ms, rms_dbfs, and peak_snr.

    Uses coarse decimation (factor 4) followed by fine sample-level refinement around the peak
    so pure Python runs in <150 ms on a Raspberry Pi 5.
    """
    m = len(chirp)
    n = len(recorded)
    start_idx = max(0, lead_samples + int(min_delay_ms * sample_rate / 1000.0))
    end_idx = min(n - m, lead_samples + int(max_delay_ms * sample_rate / 1000.0))
    if end_idx <= start_idx:
        raise ValueError("Recording too short for requested delay search window.")

    chirp_energy = sum(c * c for c in chirp) or 1e-12

    # Stage 1: Coarse search with stride 4 on both lag and inner dot product
    step = 4
    c_sub = chirp[::step]
    best_lag = start_idx
    best_corr = -1.0
    corrs: List[float] = []

    for lag in range(start_idx, end_idx, step):
        seg = recorded[lag : lag + m : step]
        dot = sum(a * b for a, b in zip(seg, c_sub))
        val = abs(dot)
        corrs.append(val)
        if val > best_corr:
            best_corr = val
            best_lag = lag

    # Stage 2: Fine sample-accurate refinement +/- 16 samples around coarse peak
    fine_start = max(start_idx, best_lag - 16)
    fine_end = min(end_idx, best_lag + 16)
    fine_lag = best_lag
    fine_corr = -1.0
    for lag in range(fine_start, fine_end + 1):
        dot = sum(recorded[lag + j] * chirp[j] for j in range(m))
        val = abs(dot)
        if val > fine_corr:
            fine_corr = val
            fine_lag = lag

    # Estimate RMS level of the received chirp window and correlation SNR
    peak_seg = recorded[fine_lag : fine_lag + m]
    rms = math.sqrt(sum(x * x for x in peak_seg) / max(1, m))
    rms_dbfs = 20.0 * math.log10(max(rms, 1e-9))

    sorted_corrs = sorted(corrs)
    median_corr = sorted_corrs[len(sorted_corrs) // 2] if sorted_corrs else 1e-9
    snr = (best_corr / max(median_corr, 1e-9))
    delay_ms = (fine_lag - lead_samples) * 1000.0 / sample_rate
    _ = chirp_energy
    return delay_ms, rms_dbfs, snr


def compute_calibration_plan(
    delays_ms: Dict[str, float],
    levels_db: Dict[str, float],
) -> Dict[str, object]:
    """Compute per-speaker alignment delays, trims, and recommended AirPlay lip-sync offset."""
    if not delays_ms:
        raise ValueError("No speaker delay measurements provided.")

    max_delay = max(delays_ms.values())
    align_delays = {
        ch: int(round(max(0.0, max_delay - delays_ms[ch])))
        for ch in CHANNELS
        if ch in delays_ms
    }

    # Reference level: average of front speakers if present, else overall average
    front_vals = [levels_db[ch] for ch in ("FL", "FR") if ch in levels_db]
    ref_db = sum(front_vals) / len(front_vals) if front_vals else (
        sum(levels_db.values()) / max(1, len(levels_db))
    )
    trims_db = {
        ch: round(max(-12.0, min(6.0, ref_db - levels_db[ch])), 1)
        for ch in CHANNELS
        if ch in levels_db
    }

    # Round recommended AirPlay lip-sync offset to nearest 10 ms, clamped to [-300, 0]
    lipsync_ms = int(round(-max_delay / 10.0) * 10)
    lipsync_ms = max(-300, min(0, lipsync_ms))

    return {
        "measured_delay_ms": {k: round(v, 1) for k, v in delays_ms.items()},
        "measured_level_dbfs": {k: round(v, 1) for k, v in levels_db.items()},
        "target_aligned_delay_ms": round(max_delay, 1),
        "align_delay_ms": align_delays,
        "recommended_trim_db": trims_db,
        "recommended_lipsync_offset_ms": lipsync_ms,
    }


def measure_channel_live(
    ch: str,
    ch_idx: int,
    mic_device: str | None,
    repeats: int,
) -> Tuple[float, float, float]:
    """Play chirp to one channel of quad_sink and capture from USB mic."""
    chirp = generate_chirp()
    delay_samples: List[float] = []
    level_samples: List[float] = []
    snr_samples: List[float] = []

    with tempfile.TemporaryDirectory(prefix="airplay-cal-") as tmp:
        tmp_path = pathlib.Path(tmp)
        probe_wav = tmp_path / f"probe_{ch}.wav"
        rec_wav = tmp_path / f"rec_{ch}.wav"
        lead_samples = write_quad_probe_wav(probe_wav, ch_idx, chirp)

        for r in range(repeats):
            rec_cmd = ["arecord", "-q", "-f", "S16_LE", "-r", str(SAMPLE_RATE), "-c", "1", "-d", "2"]
            if mic_device:
                rec_cmd.extend(["-D", mic_device])
            rec_cmd.append(str(rec_wav))

            rec_proc = subprocess.Popen(rec_cmd)
            time.sleep(0.05)  # Ensure capture stream is open before playback starts
            play_proc = subprocess.run(
                ["pw-play", "--target=quad_sink", str(probe_wav)],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                text=True,
            )
            rec_proc.wait(timeout=10)
            if play_proc.returncode != 0:
                raise RuntimeError(f"pw-play failed for {ch}: {play_proc.stderr.strip()}")

            sr, recorded = read_mono_wav(rec_wav)
            delay_ms, rms_db, snr = detect_chirp_arrival(recorded, chirp, lead_samples, sr)
            # Subtract the 50 ms pre-roll sleep between rec start and play start
            delay_samples.append(max(0.0, delay_ms - 50.0))
            level_samples.append(rms_db)
            snr_samples.append(snr)
            time.sleep(0.25)

    # Use median across repeats to reject transient room noise
    delay_samples.sort()
    level_samples.sort()
    snr_samples.sort()
    mid = len(delay_samples) // 2
    return delay_samples[mid], level_samples[mid], snr_samples[mid]


def save_to_audio_local(repo_dir: pathlib.Path, plan: Dict[str, object]) -> None:
    audio_local = repo_dir / "config" / "audio.local"
    if not audio_local.exists():
        audio_local.write_text((repo_dir / "config" / "audio.example").read_text(encoding="utf-8"), encoding="utf-8")

    txt = audio_local.read_text(encoding="utf-8")
    updates: Dict[str, str] = {
        "LIPSYNC_OFFSET_MS": str(plan["recommended_lipsync_offset_ms"]),
    }
    for ch, ms in (plan["align_delay_ms"] or {}).items():  # type: ignore[union-attr]
        updates[f"DELAY_{ch}_MS"] = str(ms)
    for ch, db in (plan["recommended_trim_db"] or {}).items():  # type: ignore[union-attr]
        updates[f"TRIM_{ch}_DB"] = f"{db:.1f}"

    for key, val in updates.items():
        if re.search(rf"^{key}=", txt, re.M):
            txt = re.sub(rf"^{key}=.*$", f'{key}="{val}"', txt, flags=re.M)
        else:
            txt += f'\n{key}="{val}"\n'
    audio_local.write_text(txt, encoding="utf-8")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Acoustic speaker delay & level calibration via USB microphone.")
    parser.add_argument("--list-mics", action="store_true", help="List ALSA capture devices and exit.")
    parser.add_argument("--mic-device", default=None, help="ALSA capture device (e.g. plughw:1,0).")
    parser.add_argument("--repeats", type=int, default=3, help="Measurements per speaker (default: 3).")
    parser.add_argument("--apply", action="store_true", help="Save computed delays/trims/lip-sync to config/audio.local and apply.")
    args = parser.parse_args(argv)

    if args.list_mics:
        subprocess.run(["arecord", "-l"], check=False)
        return 0

    repo_dir = pathlib.Path(__file__).resolve().parent.parent
    delays: Dict[str, float] = {}
    levels: Dict[str, float] = {}

    for idx, ch in enumerate(CHANNELS):
        print(f"[INFO] Measuring {ch} ({args.repeats} chirps)...", flush=True)
        delay_ms, rms_db, snr = measure_channel_live(ch, idx, args.mic_device, args.repeats)
        delays[ch] = delay_ms
        levels[ch] = rms_db
        status = "OK" if snr >= 3.0 else "LOW SNR - check mic/speaker"
        print(f"       {ch}: delay={delay_ms:.1f} ms, level={rms_db:.1f} dBFS, snr={snr:.1f}x ({status})")

    plan = compute_calibration_plan(delays, levels)
    print("\n=== Calibration Plan ===")
    print(json.dumps(plan, indent=2))

    if args.apply:
        save_to_audio_local(repo_dir, plan)
        print("[ OK ] Saved calibration values to config/audio.local")
        subprocess.run([str(repo_dir / "scripts" / "apply-audio.sh"), "--all"], check=False)

    return 0


if __name__ == "__main__":
    sys.exit(main())
