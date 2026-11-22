"""Unit tests for Stage 4 acoustic calibration (scripts/calibrate-mic.py)."""

from __future__ import annotations

import importlib.util
import pathlib
import random
import tempfile
import unittest

REPO_DIR = pathlib.Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("calibrate_mic", REPO_DIR / "scripts" / "calibrate-mic.py")
assert SPEC and SPEC.loader
cal = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cal)


class TestCalibrateMic(unittest.TestCase):
    def test_chirp_arrival_detection_accuracy(self) -> None:
        sr = 48000
        chirp = cal.generate_chirp(sample_rate=sr)
        lead_samples = int(0.30 * sr)
        true_delay_ms = 187.5
        delay_samples = int(round(true_delay_ms * sr / 1000.0))

        rng = random.Random(42)
        total = sr * 2
        recorded = [rng.uniform(-0.005, 0.005) for _ in range(total)]
        gain = 0.35
        for i, sample in enumerate(chirp):
            recorded[lead_samples + delay_samples + i] += gain * sample

        est_ms, rms_db, snr = cal.detect_chirp_arrival(recorded, chirp, lead_samples, sample_rate=sr)
        self.assertAlmostEqual(est_ms, true_delay_ms, delta=0.25)
        self.assertGreater(snr, 20.0)
        self.assertGreater(rms_db, -30.0)

    def test_wav_roundtrip(self) -> None:
        chirp = cal.generate_chirp()
        with tempfile.TemporaryDirectory() as tmp:
            wav_path = pathlib.Path(tmp) / "probe.wav"
            lead = cal.write_quad_probe_wav(wav_path, channel_index=0, chirp=chirp)
            sr, samples = cal.read_mono_wav(wav_path)
            self.assertEqual(sr, cal.SAMPLE_RATE)
            self.assertEqual(lead, int(0.30 * cal.SAMPLE_RATE))
            self.assertGreater(max(abs(s) for s in samples[lead : lead + len(chirp)]), 0.5)

    def test_calibration_plan_math(self) -> None:
        plan = cal.compute_calibration_plan(
            delays_ms={"FL": 195.0, "FR": 200.0, "RL": 212.0, "RR": 208.0},
            levels_db={"FL": -18.0, "FR": -18.0, "RL": -20.5, "RR": -19.5},
        )
        self.assertEqual(plan["align_delay_ms"], {"FL": 17, "FR": 12, "RL": 0, "RR": 4})
        self.assertEqual(plan["recommended_trim_db"], {"FL": 0.0, "FR": 0.0, "RL": 2.5, "RR": 1.5})
        self.assertEqual(plan["recommended_lipsync_offset_ms"], -210)


if __name__ == "__main__":
    unittest.main()
