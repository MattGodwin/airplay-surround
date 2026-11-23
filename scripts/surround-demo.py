#!/usr/bin/env python3
"""85-second spatial & musical 4.0 surround test sequence for airplay-surround.

Generates and caches two 48 kHz 16-bit WAV files in /tmp (instant start after first run):
  1. 0:00 - 0:52  Native 4.0 quad:
     - 0:00 - 0:10  Clockwise melodic corner chimes (FL -> FR -> RR -> RL)
     - 0:10 - 0:26  Warm electric-piano chords (front pair 8s -> full quad bloom 8s)
     - 0:26 - 0:46  360-degree circular synth arpeggio + shaker panner
     - 0:46 - 0:52  4 simultaneous woodblock sync clicks across all 4 speakers
  2. 0:53 - 1:25  Stereo music groove fed through PipeWire PSD stereo -> 4.0 upmix + EQ

Usage:
  surround-demo.py --play
  surround-demo.py --stop
  surround-demo.py --ensure-wavs
"""

from __future__ import annotations

import argparse
import array
import json
import math
import os
import pathlib
import random
import signal
import subprocess
import sys
import time
import wave

SR = 48000
QUAD_WAV = pathlib.Path("/tmp/airplay-surround-demo-quad.wav")
STEREO_WAV = pathlib.Path("/tmp/airplay-surround-demo-stereo.wav")
DURATION_S = 85


def runtime_state_path() -> pathlib.Path:
    uid = os.getuid() if hasattr(os, "getuid") else 0
    rt = pathlib.Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{uid}")) / "airplay-surround"
    rt.mkdir(parents=True, exist_ok=True)
    return rt / "demo.json"


def clamp16(x: float) -> int:
    if x > 0.95:
        x = 0.95
    elif x < -0.95:
        x = -0.95
    return int(x * 26000)


def write_wav(path: pathlib.Path, channels: int, samples_per_ch: list[list[float]]) -> None:
    n = len(samples_per_ch[0])
    inter = array.array("h", [0] * (n * channels))
    for i in range(n):
        base = i * channels
        for c in range(channels):
            inter[base + c] = clamp16(samples_per_ch[c][i])
    tmp = path.with_suffix(".tmp.wav")
    with wave.open(str(tmp), "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(2)
        wf.setframerate(SR)
        wf.writeframes(inter.tobytes())
    tmp.replace(path)


def ensure_wavs() -> None:
    if QUAD_WAV.is_file() and STEREO_WAV.is_file():
        return

    rng = random.Random(42)

    # Part 1: 52s native 4.0 quad (0=FL, 1=FR, 2=RL, 3=RR)
    dur_q = 52
    n_q = dur_q * SR
    ch = [[0.0] * n_q for _ in range(4)]

    # 0:00 - 0:10 Clockwise corner chimes
    order = [(0, 261.63), (1, 329.63), (3, 392.00), (2, 523.25)]
    for idx, (c, freq) in enumerate(order):
        t0 = int((0.5 + idx * 2.2) * SR)
        length = int(1.8 * SR)
        for k in range(length):
            t = k / SR
            env = min(1.0, t / 0.015) * math.exp(-t * 2.4)
            s = (
                0.65 * math.sin(2 * math.pi * freq * t)
                + 0.22 * math.sin(2 * math.pi * freq * 2.0 * t) * math.exp(-t * 3.0)
                + 0.10 * math.sin(2 * math.pi * freq * 3.0 * t) * math.exp(-t * 5.0)
            )
            ch[c][t0 + k] += 0.42 * env * s

    # 0:10 - 0:26 Warm electric-piano chords (Fronts only -> Full 4.0 bloom)
    chords = [
        [220.00, 261.63, 329.63, 392.00],
        [174.61, 220.00, 261.63, 329.63],
        [196.00, 246.94, 293.66, 392.00],
        [164.81, 246.94, 293.66, 329.63],
    ]
    for bar in range(8):
        notes = chords[bar % 4]
        t0 = int((10.0 + bar * 2.0) * SR)
        length = int(2.0 * SR)
        rear_amt = 0.0 if bar < 4 else 0.75
        for k in range(length):
            t = k / SR
            env = min(1.0, t / 0.04) * math.exp(-t * 0.9)
            trem = 1.0 + 0.08 * math.sin(2 * math.pi * 4.2 * t)
            val = 0.0
            for f in notes:
                val += 0.28 * math.sin(2 * math.pi * f * t) + 0.06 * math.sin(2 * math.pi * 2 * f * t) * math.exp(-t * 3.5)
            s = 0.36 * env * trem * val
            ch[0][t0 + k] += s * (0.95 + 0.05 * math.sin(2 * math.pi * 0.5 * t))
            ch[1][t0 + k] += s * (0.95 - 0.05 * math.sin(2 * math.pi * 0.5 * t))
            if rear_amt > 0.0:
                k_del = max(0, k - int(0.014 * SR))
                t_d = k_del / SR
                env_d = min(1.0, t_d / 0.04) * math.exp(-t_d * 0.9)
                ch[2][t0 + k] += rear_amt * 0.32 * env_d * val
                ch[3][t0 + k] += rear_amt * 0.32 * env_d * val

    # 0:26 - 0:46 Smooth 360-degree circular panner
    arp = [261.63, 329.63, 392.00, 493.88, 523.25, 493.88, 392.00, 329.63]
    t_start = int(26.0 * SR)
    seg_len = int(20.0 * SR)
    step_s = 0.25
    angles = [0.0, math.pi * 0.5, math.pi * 1.5, math.pi]  # FL, FR, RL, RR
    for k in range(seg_len):
        t = k / SR
        ang = 2 * math.pi * t / 8.0
        w = [max(0.0, math.cos(ang - a)) ** 1.6 for a in angles]
        norm = math.sqrt(sum(x * x for x in w)) or 1.0
        w = [x / norm for x in w]

        step_idx = int(t / step_s)
        st = t - step_idx * step_s
        freq = arp[step_idx % len(arp)]
        env = min(1.0, st / 0.012) * math.exp(-st * 6.5)
        lead = 0.38 * env * (0.75 * math.sin(2 * math.pi * freq * st) + 0.25 * math.sin(2 * math.pi * 2 * freq * st))
        sh_env = math.exp(-st * 35.0)
        shaker = 0.06 * sh_env * (rng.random() * 2.0 - 1.0)
        fade = min(1.0, t / 0.5) * min(1.0, (20.0 - t) / 0.8)
        sig = fade * (lead + shaker)
        for c in range(4):
            ch[c][t_start + k] += sig * w[c]

    # 0:46 - 0:52 Simultaneous soft woodblock sync taps
    for tap in range(4):
        t0 = int((46.8 + tap * 1.0) * SR)
        for k in range(int(0.18 * SR)):
            t = k / SR
            env = min(1.0, t / 0.002) * math.exp(-t * 32.0)
            s = 0.35 * env * (math.sin(2 * math.pi * 780 * t) + 0.4 * math.sin(2 * math.pi * 1560 * t))
            for c in range(4):
                ch[c][t0 + k] += s

    write_wav(QUAD_WAV, 4, ch)

    # Part 2: 32s stereo music groove (live PipeWire PSD stereo -> 4.0 upmix + EQ)
    dur_s = 32
    n_s = dur_s * SR
    st_ch = [[0.0] * n_s, [0.0] * n_s]
    bpm = 104.0
    beat_s = 60.0 / bpm
    bass_prog = [110.0, 110.0, 146.83, 130.81, 164.81, 164.81, 130.81, 146.83]
    pad_prog = [
        [220.0, 261.63, 329.63, 392.0],
        [146.83, 220.0, 261.63, 349.23],
        [130.81, 196.0, 246.94, 329.63],
        [164.81, 246.94, 293.66, 392.0],
    ]
    melody = [
        523.25, 0, 659.25, 587.33, 523.25, 493.88, 440.0, 0,
        392.0, 440.0, 523.25, 0, 587.33, 523.25, 493.88, 440.0,
    ]
    for i in range(n_s):
        t = i / SR
        fade = min(1.0, t / 1.0) * min(1.0, (dur_s - t) / 1.5)
        b_pos = t / beat_s
        b_idx = int(b_pos)
        bt = (b_pos - b_idx) * beat_s
        bar = (b_idx // 4) % 4

        kick_env = math.exp(-bt * 16.0)
        kick_f = 58.0 + 95.0 * math.exp(-bt * 35.0)
        kick = 0.28 * kick_env * math.sin(2 * math.pi * kick_f * bt) if (b_idx % 2 == 0) else 0.0

        snare = 0.0
        if b_idx % 2 == 1:
            sn_env = math.exp(-bt * 22.0)
            snare = 0.14 * sn_env * ((rng.random() * 2 - 1) * 0.7 + 0.3 * math.sin(2 * math.pi * 210 * bt))

        bf = bass_prog[(b_idx // 2) % len(bass_prog)]
        b_env = min(1.0, bt / 0.01) * math.exp(-bt * 3.0)
        bass = 0.22 * b_env * (0.75 * math.sin(2 * math.pi * bf * t) + 0.25 * math.sin(2 * math.pi * 2 * bf * t))

        pad_l = pad_r = 0.0
        for f in pad_prog[bar]:
            pad_l += math.sin(2 * math.pi * (f * 0.9985) * t)
            pad_r += math.sin(2 * math.pi * (f * 1.0015) * t)
        pad_l *= 0.085
        pad_r *= 0.085

        m_step = int(b_pos * 2)
        mt = (b_pos * 2 - m_step) * (beat_s / 2.0)
        mf = melody[m_step % len(melody)]
        mel_l = mel_r = 0.0
        if mf > 0:
            m_env = min(1.0, mt / 0.008) * math.exp(-mt * 7.0)
            ms = 0.22 * m_env * (0.7 * math.sin(2 * math.pi * mf * mt) + 0.3 * math.sin(2 * math.pi * 2 * mf * mt))
            pan = 0.5 + 0.35 * math.sin(m_step * 0.9)
            mel_l = ms * (1.0 - pan * 0.6)
            mel_r = ms * (0.4 + pan * 0.6)

        st_ch[0][i] = fade * (kick + snare * 0.9 + bass + pad_l + mel_l)
        st_ch[1][i] = fade * (kick + snare * 1.1 + bass + pad_r + mel_r)

    write_wav(STEREO_WAV, 2, st_ch)


def stop_existing() -> bool:
    state_file = runtime_state_path()
    stopped = False
    if state_file.is_file():
        try:
            data = json.loads(state_file.read_text(encoding="utf-8"))
            pid = int(data.get("pid", 0))
            if pid > 1 and pid != os.getpid():
                try:
                    os.killpg(os.getpgid(pid), signal.SIGTERM)
                    stopped = True
                except ProcessLookupError:
                    pass
                except PermissionError:
                    os.kill(pid, signal.SIGTERM)
                    stopped = True
        except Exception:
            pass
        try:
            state_file.unlink()
        except OSError:
            pass
    # Also ensure no stray pw-play for demo WAVs remains
    subprocess.run(["pkill", "-f", "airplay-surround-demo-"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return stopped


def pick_target_sinks() -> tuple[str, str]:
    quad_target = "quad_sink"
    stereo_target = "quad_sink"
    try:
        out = subprocess.check_output(["pw-dump", "Node"], text=True, stderr=subprocess.DEVNULL, timeout=3)
        if '"quad_sink"' in out:
            quad_target = "quad_sink"
        if '"quad_upmix_in"' in out:
            stereo_target = "quad_upmix_in"
    except Exception:
        pass
    return quad_target, stereo_target


def play_demo() -> int:
    stop_existing()
    ensure_wavs()

    state_file = runtime_state_path()
    child: subprocess.Popen[bytes] | None = None

    def cleanup(_sig=None, _frame=None) -> None:
        nonlocal child
        if child and child.poll() is None:
            try:
                child.terminate()
                child.wait(timeout=2)
            except Exception:
                child.kill()
        try:
            state_file.unlink()
        except OSError:
            pass
        if _sig is not None:
            sys.exit(0)

    signal.signal(signal.SIGTERM, cleanup)
    signal.signal(signal.SIGINT, cleanup)

    quad_target, stereo_target = pick_target_sinks()
    state_file.write_text(
        json.dumps({"pid": os.getpid(), "started_at": time.time(), "duration_s": DURATION_S}),
        encoding="utf-8",
    )

    try:
        child = subprocess.Popen(["pw-play", f"--target={quad_target}", "--channel-map=FL,FR,RL,RR", str(QUAD_WAV)])
        if child.wait() != 0:
            return 1
        time.sleep(0.8)
        child = subprocess.Popen(["pw-play", f"--target={stereo_target}", "--channel-map=FL,FR", str(STEREO_WAV)])
        return child.wait()
    finally:
        cleanup()


def main() -> int:
    parser = argparse.ArgumentParser(description="Surround sound & music test sequence")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--play", action="store_true", help="Play the 85s surround test sequence")
    group.add_argument("--stop", action="store_true", help="Stop any running surround test sequence")
    group.add_argument("--ensure-wavs", action="store_true", help="Pre-generate cached WAV files")
    args = parser.parse_args()

    if args.ensure_wavs:
        ensure_wavs()
        print("WAV files ready")
        return 0
    if args.stop:
        stop_existing()
        print("Stopped")
        return 0
    return play_demo()


if __name__ == "__main__":
    raise SystemExit(main())
