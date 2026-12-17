"""Tests for dataset path security, leakage detection, veto gates, and config rules."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from poseeval.dataset import (
    SCENARIOS,
    SCHEMA_VERSION,
    VETO_FIELDS,
    DatasetSecurityError,
    UnsafePathError,
    ensure_safe_output_dir,
    load_dataset,
    resolve_safe_relative_path,
)
from poseeval.gates import (
    build_default_config,
    check_config_calibration,
    evaluate_gates,
    load_config,
)
from poseeval.metrics import evaluate_candidate_metrics
from poseeval.png import encode_png


def _pose(dx: float = 0.0) -> list:
    pts = [
        [32.0, 14.0, 2],
        [30.0, 13.0, 2],
        [34.0, 13.0, 2],
        [28.0, 14.0, 2],
        [36.0, 14.0, 2],
        [26.0, 22.0, 2],
        [38.0, 22.0, 2],
        [23.0, 30.0, 2],
        [41.0, 30.0, 2],
        [22.0, 37.0, 2],
        [42.0, 37.0, 2],
        [28.0, 38.0, 2],
        [36.0, 38.0, 2],
        [27.0, 46.0, 2],
        [37.0, 46.0, 2],
        [27.0, 54.0, 2],
        [37.0, 54.0, 2],
    ]
    return [[x + dx if i <= 10 else x, y, v] for i, (x, y, v) in enumerate(pts)]


def _write_basic_item_files(root: Path, item_id: str, seed_offset: float = 0.0) -> dict:
    w, h = 16, 16
    orig_px = []
    cand_px = []
    mask_px = []
    for y in range(h):
        for x in range(w):
            in_person = 4 <= x < 12 and 2 <= y < 14
            mask_px.append(0.0 if in_person else 1.0)
            if in_person:
                base = 0.2 + 0.03 * x
                orig_px.extend([base, base + 0.05, base + 0.1])
                cand_px.extend([min(0.9, base + 0.15) if x < 8 else max(0.05, base - 0.1), base, base + 0.05])
            else:
                bg = 0.2 + 0.02 * ((x + int(seed_offset * 10)) % 8)
                orig_px.extend([bg, bg, bg])
                cand_px.extend([bg, bg, bg])

    encode_png(root / f"{item_id}_orig.png", w, h, 3, orig_px)
    encode_png(root / f"{item_id}_v1.png", w, h, 3, cand_px)
    encode_png(root / f"{item_id}_mask.png", w, h, 1, mask_px)
    return {
        "original": f"{item_id}_orig.png",
        "v1": f"{item_id}_v1.png",
        "mask": f"{item_id}_mask.png",
    }


def _make_manifest_item(
    item_id: str,
    files: dict,
    split: str = "test",
    subject_group: str = "sg_1",
    mode: str = "posture_correct",
    scenarios: list = None,
    veto_val: str = "pass",
) -> dict:
    return {
        "id": item_id,
        "subject_group": subject_group,
        "split": split,
        "mode": mode,
        "scenarios": scenarios or ["frontal", "standing"],
        "license": {"source": "unit-test", "consent": True, "license_id": "TEST-1"},
        "original": files["original"],
        "candidates": {"v1": files["v1"]},
        "preserve_mask": files["mask"],
        "keypoints": {
            "original": {"body": _pose(5.0)},
            "target": {"body": _pose(0.0)},
            "candidates": {"v1": {"body": _pose(0.5)}},
        },
        "support_points": {
            "original": {"left_foot": [27.0, 54.0], "right_foot": [37.0, 54.0]},
            "candidates": {"v1": {"left_foot": [27.0, 54.0], "right_foot": [37.0, 54.0]}},
        },
        "embeddings": {
            "original": {
                "face": {"model": "m", "dim": 2, "vector": [1.0, 0.0]},
                "clothing": {"model": "m", "dim": 2, "vector": [1.0, 0.0]},
            },
            "candidates": {
                "v1": {
                    "face": {"model": "m", "dim": 2, "vector": [0.99, 0.1]},
                    "clothing": {"model": "m", "dim": 2, "vector": [0.99, 0.1]},
                }
            },
        },
        "veto": {
            "v1": {
                "source": "human",
                **{vf: veto_val for vf in VETO_FIELDS},
            }
        },
    }


class DatasetAndGatesTests(unittest.TestCase):
    def test_dataset_inside_git_repo_rejected(self) -> None:
        # Use existing read-only path inside the git repo (no writes to repo)
        repo_subdir = Path(__file__).resolve().parent
        with self.assertRaises(DatasetSecurityError):
            load_dataset(repo_subdir, allow_synthetic=False)

        # Even --allow-synthetic refuses a non-synthetic repo path
        with self.assertRaises(DatasetSecurityError):
            load_dataset(repo_subdir, allow_synthetic=True)

        # Output dir inside repo outside scripts/pose_eval/out/ is rejected
        with self.assertRaises(DatasetSecurityError):
            ensure_safe_output_dir(repo_subdir / "blocked_out")

        # Output dir under scripts/pose_eval/out/ is allowed
        allowed_out = repo_subdir.parent / "out" / "dryrun_check"
        ensure_safe_output_dir(allowed_out)

    def test_absolute_and_parent_traversal_paths_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            (tmp / "ok.txt").write_text("hi", encoding="utf-8")
            with self.assertRaises(UnsafePathError):
                resolve_safe_relative_path(tmp, "/etc/passwd")
            with self.assertRaises(UnsafePathError):
                resolve_safe_relative_path(tmp, "../ok.txt")
            with self.assertRaises(UnsafePathError):
                resolve_safe_relative_path(tmp, "sub/../../ok.txt")
            with self.assertRaises(UnsafePathError):
                resolve_safe_relative_path(tmp, "~/ok.txt")

            # Also verified via load_dataset
            files = _write_basic_item_files(tmp, "item1")
            item = _make_manifest_item("item1", files)
            item["original"] = "/tmp/abs.png"
            item["preserve_mask"] = "../escape.png"
            (tmp / "manifest.json").write_text(
                json.dumps({"schema_version": SCHEMA_VERSION, "items": [item]}),
                encoding="utf-8",
            )
            ds = load_dataset(tmp)
            self.assertTrue(ds.unsafe_paths)
            self.assertGreaterEqual(len(ds.items[0].validation.unsafe_paths), 2)

    def test_leakage_and_duplicate_detection(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            f1 = _write_basic_item_files(tmp, "i1", seed_offset=0.1)
            f2 = _write_basic_item_files(tmp, "i2", seed_offset=0.7)
            f3 = _write_basic_item_files(tmp, "i3", seed_offset=1.3)
            # Make i3's original an exact byte duplicate of i1's original
            (tmp / f3["original"]).write_bytes((tmp / f1["original"]).read_bytes())

            items = [
                _make_manifest_item("i1", f1, split="calib", subject_group="sg_leak"),
                _make_manifest_item("i2", f2, split="test", subject_group="sg_leak"),
                _make_manifest_item("i3", f3, split="test", subject_group="sg_3"),
            ]
            (tmp / "manifest.json").write_text(
                json.dumps({"schema_version": SCHEMA_VERSION, "items": items}),
                encoding="utf-8",
            )
            ds = load_dataset(tmp)
            self.assertEqual(len(ds.cross_split_leakage), 1)
            self.assertEqual(ds.cross_split_leakage[0]["subject_group"], "sg_leak")
            self.assertEqual(len(ds.duplicate_sha256_leakage), 1)
            self.assertEqual(ds.duplicate_sha256_leakage[0]["item_ids"], ["i1", "i3"])

    def test_veto_unknown_or_missing_fails_and_null_threshold_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            f1 = _write_basic_item_files(tmp, "i1")
            item_unknown = _make_manifest_item("i1", f1, veto_val="unknown")
            item_missing = _make_manifest_item("i2", f1)
            del item_missing["veto"]["v1"]["finger_joints"]
            del item_missing["keypoints"]["target"]

            (tmp / "manifest.json").write_text(
                json.dumps({"schema_version": SCHEMA_VERSION, "items": [item_unknown, item_missing]}),
                encoding="utf-8",
            )
            ds = load_dataset(tmp)

            # Default config has all null thresholds -> uncalibrated and must reject
            cfg_dict = build_default_config()
            cfg_path = tmp / "cfg_null.json"
            cfg_path.write_text(json.dumps(cfg_dict), encoding="utf-8")
            cfg_null = load_config(cfg_path)
            self.assertTrue(check_config_calibration(cfg_null))

            # Verify no 0.7 threshold anywhere in default config
            for m_cfg in cfg_null.modes.values():
                for spec in m_cfg.thresholds.values():
                    self.assertIsNone(spec.value)
                    self.assertFalse(spec.calibrated)

            m0 = evaluate_candidate_metrics(ds.items[0], "v1", ds, min_mask_pixels=4)
            dec0 = evaluate_gates(ds.items[0], "v1", m0, cfg_null)
            self.assertFalse(dec0.passed)
            self.assertIsNone(dec0.rank_score)
            self.assertTrue(any(r.startswith("veto_unknown:") for r in dec0.rejection_reasons))
            self.assertTrue(any(r.startswith("threshold_unset:") for r in dec0.rejection_reasons))

            m1 = evaluate_candidate_metrics(ds.items[1], "v1", ds, min_mask_pixels=4)
            dec1 = evaluate_gates(ds.items[1], "v1", m1, cfg_null)
            self.assertFalse(dec1.passed)
            self.assertIn("keypoints.target", ds.items[1].validation.missing_annotations)
            self.assertIn("veto.v1.finger_joints", ds.items[1].validation.missing_annotations)

    def test_pixel_only_config_rejected_and_color_only_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            bad_cfg = build_default_config()
            bad_cfg["modes"]["posture_correct"]["required_metrics"] = ["bg_psnr"]
            bad_path = tmp / "bad_cfg.json"
            bad_path.write_text(json.dumps(bad_cfg), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "solely on bg_psnr"):
                load_config(bad_path)

            # Test color_only gate and expected_skip gate
            f1 = _write_basic_item_files(tmp, "c1")
            # Overwrite v1 with pure affine color shift of orig person region
            w, h = 16, 16
            orig_px = []
            cand_px = []
            mask_px = []
            for y in range(h):
                for x in range(w):
                    in_person = 4 <= x < 12 and 2 <= y < 14
                    mask_px.append(0.0 if in_person else 1.0)
                    if in_person:
                        v = 0.1 + 0.05 * (x - 4)
                        orig_px.extend([v, v + 0.05, v + 0.1])
                        cand_px.extend([v * 0.6 + 0.25, (v + 0.05) * 0.6 + 0.25, (v + 0.1) * 0.6 + 0.25])
                    else:
                        orig_px.extend([0.5, 0.5, 0.5])
                        cand_px.extend([0.5, 0.5, 0.5])
            encode_png(tmp / f1["original"], w, h, 3, orig_px)
            encode_png(tmp / f1["v1"], w, h, 3, cand_px)
            encode_png(tmp / f1["mask"], w, h, 1, mask_px)

            item_color = _make_manifest_item("c1", f1)
            item_color["keypoints"]["candidates"]["v1"] = item_color["keypoints"]["original"]

            # Expected skip modified vs unchanged
            f2 = _write_basic_item_files(tmp, "es1")
            item_skip_mod = _make_manifest_item("es1", f2, scenarios=["expected_skip"])

            (tmp / "manifest.json").write_text(
                json.dumps({"schema_version": SCHEMA_VERSION, "items": [item_color, item_skip_mod]}),
                encoding="utf-8",
            )
            cfg_dict = build_default_config()
            for m in cfg_dict["modes"].values():
                m["thresholds"] = {
                    "bg_psnr_min": {"value": 30.0, "calibrated": True, "calibration_ref": "cal-ref"},
                    "face_cosine_min": {"value": 0.85, "calibrated": True, "calibration_ref": "cal-ref"},
                    "clothing_cosine_min": {"value": 0.85, "calibrated": True, "calibration_ref": "cal-ref"},
                    "pose_pck_improvement_min": {"value": 0.05, "calibrated": True, "calibration_ref": "cal-ref"},
                    "pose_oks_improvement_min": {"value": 0.02, "calibrated": True, "calibration_ref": "cal-ref"},
                    "support_drift_max": {"value": 0.05, "calibrated": True, "calibration_ref": "cal-ref"},
                }
            cfg_path = tmp / "cfg_ok.json"
            cfg_path.write_text(json.dumps(cfg_dict), encoding="utf-8")
            cfg = load_config(cfg_path)
            ds = load_dataset(tmp)

            m_color = evaluate_candidate_metrics(ds.items[0], "v1", ds, min_mask_pixels=4)
            self.assertTrue(m_color.color_only)
            dec_color = evaluate_gates(ds.items[0], "v1", m_color, cfg)
            self.assertFalse(dec_color.passed)
            self.assertIn("color_only", dec_color.rejection_reasons)
            self.assertIsNone(dec_color.rank_score)

            m_skip = evaluate_candidate_metrics(ds.items[1], "v1", ds, min_mask_pixels=4)
            dec_skip = evaluate_gates(ds.items[1], "v1", m_skip, cfg)
            self.assertFalse(dec_skip.passed)
            self.assertIn("expected_skip_modified", dec_skip.rejection_reasons)


if __name__ == "__main__":
    unittest.main()
