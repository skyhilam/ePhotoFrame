"""End-to-end tests for synth, validate, compare, coverage tables, and ACCEPTED/NOT_ACCEPTED."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from poseeval.dataset import MODES, SCENARIOS, SCHEMA_VERSION, VETO_FIELDS, load_dataset
from poseeval.gates import build_default_config, load_config
from poseeval.png import encode_png
from poseeval.report import (
    EXIT_ACCEPTED,
    EXIT_ERROR,
    EXIT_NOT_ACCEPTED,
    _collect_acceptance_status,
    compute_scenario_coverage,
    run_compare,
    run_validate,
)
from poseeval.synth import generate_synthetic_dataset

POSE_EVAL_CLI = Path(__file__).resolve().parent.parent / "pose_eval.py"


def _pose(dx: float = 0.0) -> list:
    pts = [
        [8.0, 3.0, 2],
        [7.0, 2.5, 2],
        [9.0, 2.5, 2],
        [6.5, 3.0, 2],
        [9.5, 3.0, 2],
        [6.0, 5.0, 2],
        [10.0, 5.0, 2],
        [5.0, 7.5, 2],
        [11.0, 7.5, 2],
        [4.5, 9.5, 2],
        [11.5, 9.5, 2],
        [6.5, 9.5, 2],
        [9.5, 9.5, 2],
        [6.5, 12.0, 2],
        [9.5, 12.0, 2],
        [6.5, 14.5, 2],
        [9.5, 14.5, 2],
    ]
    return [[x + dx if i <= 10 else x, y, v] for i, (x, y, v) in enumerate(pts)]


def _build_valid_golden_dataset(root: Path, n_test: int = 100) -> Path:
    """Build a valid non-synthetic-flagged fixture in tempfile for acceptance tests."""
    w, h = 16, 16
    mask_px = [
        0.0 if (4 <= x < 12 and 2 <= y < 15) else 1.0
        for y in range(h)
        for x in range(w)
    ]
    mask_rel = "mask.png"
    encode_png(root / mask_rel, w, h, 1, mask_px)

    items = []
    for idx in range(n_test):
        # Vary bg pixels cleanly per idx so each image has a unique SHA-256 and distinct aHash.
        orig_px = []
        v1_px = []
        v2_px = []
        for y in range(h):
            for x in range(w):
                in_p = 4 <= x < 12 and 2 <= y < 15
                if in_p:
                    base = 0.2 + 0.04 * (x - 4)
                    orig_px.extend([base, base + 0.05, base + 0.1])
                    v1_px.extend([min(0.9, base + 0.08), base + 0.02, base + 0.06])
                    v2_px.extend([max(0.05, base - 0.05), base + 0.12, base + 0.03])
                else:
                    # Bit pattern from idx ensures unique SHA-256 and unique 8x8 aHash
                    block_bit = 1.0 if ((idx >> (((y // 4) * 4 + (x // 4)) % 10)) & 1) else 0.0
                    bg = 0.15 + 0.65 * block_bit + 0.004 * (idx % 20)
                    orig_px.extend([bg, bg, bg])
                    v1_px.extend([bg, bg, bg])
                    v2_px.extend([bg, bg, bg])

        item_id = f"gold_{idx + 1:04d}"
        orig_rel = f"img/{item_id}_o.png"
        v1_rel = f"img/{item_id}_v1.png"
        v2_rel = f"img/{item_id}_v2.png"
        encode_png(root / orig_rel, w, h, 3, orig_px)

        sc = SCENARIOS[idx % len(SCENARIOS)]
        if sc == "expected_skip":
            (root / v1_rel).write_bytes((root / orig_rel).read_bytes())
            (root / v2_rel).write_bytes((root / orig_rel).read_bytes())
            p_v1 = _pose(2.5)
            p_v2 = _pose(2.5)
            p_orig = _pose(2.5)
        else:
            encode_png(root / v1_rel, w, h, 3, v1_px)
            encode_png(root / v2_rel, w, h, 3, v2_px)
            p_orig = _pose(2.5)
            p_v1 = _pose(1.2)
            p_v2 = _pose(0.1)

        items.append(
            {
                "id": item_id,
                "subject_group": f"sg_{idx:04d}",
                "split": "test",
                "mode": MODES[idx % len(MODES)],
                "scenarios": [sc],
                "license": {"source": "licensed-fixture", "consent": True, "license_id": f"LIC-{idx}"},
                "original": orig_rel,
                "candidates": {"v1": v1_rel, "v2": v2_rel},
                "preserve_mask": mask_rel,
                "keypoints": {
                    "original": {"body": p_orig},
                    "target": {"body": _pose(0.0)},
                    "candidates": {"v1": {"body": p_v1}, "v2": {"body": p_v2}},
                },
                "support_points": {
                    "original": {"left_foot": [6.5, 14.5], "right_foot": [9.5, 14.5]},
                    "candidates": {
                        "v1": {"left_foot": [6.5, 14.5], "right_foot": [9.5, 14.5]},
                        "v2": {"left_foot": [6.5, 14.5], "right_foot": [9.5, 14.5]},
                    },
                },
                "embeddings": {
                    "original": {
                        "face": {"model": "real-face-v1", "dim": 2, "vector": [1.0, 0.0]},
                        "clothing": {"model": "real-cloth-v1", "dim": 2, "vector": [1.0, 0.0]},
                    },
                    "candidates": {
                        "v1": {
                            "face": {"model": "real-face-v1", "dim": 2, "vector": [0.99, 0.1]},
                            "clothing": {"model": "real-cloth-v1", "dim": 2, "vector": [0.99, 0.1]},
                        },
                        "v2": {
                            "face": {"model": "real-face-v1", "dim": 2, "vector": [0.999, 0.02]},
                            "clothing": {"model": "real-cloth-v1", "dim": 2, "vector": [0.999, 0.02]},
                        },
                    },
                },
                "veto": {
                    "v1": {"source": "human", **{vf: "pass" for vf in VETO_FIELDS}},
                    "v2": {"source": "vlm:test-vlm", **{vf: "pass" for vf in VETO_FIELDS}},
                },
            }
        )

    (root / "manifest.json").write_text(
        json.dumps({"schema_version": SCHEMA_VERSION, "items": items}),
        encoding="utf-8",
    )

    cfg = build_default_config()
    cfg["evaluation"]["min_mask_pixels"] = 16
    cfg["evaluation"]["ahash_max_hamming"] = 0
    cfg["acceptance"]["min_scenario_counts"] = {sc: 2 for sc in SCENARIOS}
    for m in cfg["modes"].values():
        m["thresholds"] = {
            "bg_psnr_min": {"value": 30.0, "calibrated": True, "calibration_ref": "calib-run-2026"},
            "face_cosine_min": {"value": 0.85, "calibrated": True, "calibration_ref": "calib-run-2026"},
            "clothing_cosine_min": {"value": 0.85, "calibrated": True, "calibration_ref": "calib-run-2026"},
            "pose_pck_improvement_min": {"value": 0.05, "calibrated": True, "calibration_ref": "calib-run-2026"},
            "pose_oks_improvement_min": {"value": 0.01, "calibrated": True, "calibration_ref": "calib-run-2026"},
            "support_drift_max": {"value": 0.05, "calibrated": True, "calibration_ref": "calib-run-2026"},
        }
    cfg_path = root / "config.json"
    cfg_path.write_text(json.dumps(cfg), encoding="utf-8")
    return cfg_path


class ReportAndSynthTests(unittest.TestCase):
    def test_synth_reproducible_and_end_to_end_cli_compare(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            synth_a = tmp / "synth_a"
            synth_b = tmp / "synth_b"
            out_dir = tmp / "out"

            # Run CLI synth twice with same seed -> reproducible output
            p1 = subprocess.run(
                [sys.executable, str(POSE_EVAL_CLI), "synth", "--out", str(synth_a), "--n", "18", "--seed", "77"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p1.returncode, 0, msg=p1.stderr)
            p2 = subprocess.run(
                [sys.executable, str(POSE_EVAL_CLI), "synth", "--out", str(synth_b), "--n", "18", "--seed", "77"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p2.returncode, 0, msg=p2.stderr)
            self.assertEqual(
                (synth_a / "manifest.json").read_text(encoding="utf-8"),
                (synth_b / "manifest.json").read_text(encoding="utf-8"),
            )

            # Validate synthetic dataset -> NOT_ACCEPTED (exit 3)
            pv = subprocess.run(
                [
                    sys.executable,
                    str(POSE_EVAL_CLI),
                    "validate",
                    "--dataset",
                    str(synth_a),
                    "--config",
                    str(synth_a / "config.json"),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(pv.returncode, EXIT_NOT_ACCEPTED, msg=pv.stderr)
            val_json = json.loads(pv.stdout)
            self.assertEqual(val_json["status"], "NOT_ACCEPTED")
            self.assertTrue(val_json["synthetic"])
            self.assertEqual(len(val_json["leakage"]["cross_split_subject_group"]), 1)
            self.assertEqual(len(val_json["leakage"]["duplicate_sha256"]), 1)
            self.assertIn("synth_0008_missing_annotation", val_json["missing_annotations_by_item"])

            # End-to-end compare -> exit 3 (NOT_ACCEPTED) and writes report.json + report.md marked SYNTHETIC
            pc = subprocess.run(
                [
                    sys.executable,
                    str(POSE_EVAL_CLI),
                    "compare",
                    "--dataset",
                    str(synth_a),
                    "--config",
                    str(synth_a / "config.json"),
                    "--baseline",
                    "v1",
                    "--candidate",
                    "v2",
                    "--out",
                    str(out_dir),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(pc.returncode, EXIT_NOT_ACCEPTED, msg=pc.stderr)
            report_json = json.loads((out_dir / "report.json").read_text(encoding="utf-8"))
            report_md = (out_dir / "report.md").read_text(encoding="utf-8")

            self.assertEqual(report_json["status"], "NOT_ACCEPTED")
            self.assertTrue(report_json["synthetic"])
            self.assertIn("SYNTHETIC DATA", report_md)
            self.assertIn("NOT_ACCEPTED", report_md)

            # Verify synthetic rejection reasons appear for v2
            v2_rejected = {r["item_id"]: r["rejection_reasons"] for r in report_json["rejected_items"]["v2"]}
            self.assertIn("threshold_failed:bg_psnr", v2_rejected["synth_0003_bg_modified"])
            self.assertIn("color_only", v2_rejected["synth_0004_color_only"])
            self.assertIn("invalid_metric:face_cosine", v2_rejected["synth_0005_nan_embedding"])
            self.assertIn("invalid_metric:clothing_cosine", v2_rejected["synth_0006_dim_mismatch"])
            self.assertIn("invalid_metric:face_cosine", v2_rejected["synth_0007_model_mismatch"])
            self.assertIn("veto_unknown:finger_joints", v2_rejected["synth_0008_missing_annotation"])
            self.assertIn("invalid_metric:bg_psnr", v2_rejected["synth_0009_size_mismatch"])
            self.assertIn("expected_skip_modified", v2_rejected["synth_0012_expected_skip_modified"])

            # Passing items are ranked, rejected items are excluded from ranked_passed
            ranked_ids = {r["item_id"] for r in report_json["ranked_passed"]["v2"]}
            self.assertIn("synth_0002_pass_dup_src", ranked_ids)
            self.assertNotIn("synth_0004_color_only", ranked_ids)

    def test_under_100_uncalibrated_missing_and_coverage_counts(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds_dir = tmp / "small_ds"
            ds_dir.mkdir()
            # 15 items (< 100)
            cfg_path = _build_valid_golden_dataset(ds_dir, n_test=15)

            # Uncalibrated config
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            cfg["modes"]["posture_correct"]["thresholds"]["bg_psnr_min"]["calibrated"] = False
            cfg["acceptance"]["min_scenario_counts"]["frontal"] = 5
            cfg_path.write_text(json.dumps(cfg), encoding="utf-8")

            # Remove one annotation on item 0
            manifest = json.loads((ds_dir / "manifest.json").read_text(encoding="utf-8"))
            del manifest["items"][0]["keypoints"]["target"]
            (ds_dir / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

            out_dir = tmp / "out"
            rep, code = run_compare(
                dataset_dir=ds_dir,
                config_path=cfg_path,
                baseline="v1",
                candidate="v2",
                out_dir=out_dir,
            )
            self.assertEqual(code, EXIT_NOT_ACCEPTED)
            self.assertEqual(rep["status"], "NOT_ACCEPTED")
            reasons_joined = " ".join(rep["not_accepted_reasons"])
            self.assertIn("insufficient_test_items:15<100", reasons_joined)
            self.assertIn("threshold_uncalibrated:posture_correct.bg_psnr_min", reasons_joined)
            self.assertIn("missing_annotations:1_items", reasons_joined)
            self.assertIn("insufficient_scenarios:frontal", reasons_joined)

            # Verify coverage table counts sum accurately
            cov_rows = {r["scenario"]: r for r in rep["scenario_coverage"]["rows"]}
            self.assertEqual(sum(r["test_count"] for r in cov_rows.values()), 15)
            self.assertEqual(cov_rows["frontal"]["test_count"], 2)
            self.assertEqual(cov_rows["frontal"]["status"], "insufficient")

    def test_accepted_100_items_happy_path_and_cli_repo_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds_dir = tmp / "gold_ds"
            ds_dir.mkdir()
            cfg_path = _build_valid_golden_dataset(ds_dir, n_test=100)
            out_dir = tmp / "out"

            rep, code = run_compare(
                dataset_dir=ds_dir,
                config_path=cfg_path,
                baseline="v1",
                candidate="v2",
                out_dir=out_dir,
            )
            self.assertEqual(code, EXIT_ACCEPTED, msg=rep["not_accepted_reasons"])
            self.assertEqual(rep["status"], "ACCEPTED")
            self.assertFalse(rep["synthetic"])
            self.assertEqual(rep["version_summary"]["v2"]["passed"], 100)
            self.assertGreater(rep["pairwise_overall"]["candidate_wins"], 0)

            # CLI refuses dataset inside git repo (read-only path check)
            repo_dir = Path(__file__).resolve().parent
            p_repo = subprocess.run(
                [sys.executable, str(POSE_EVAL_CLI), "validate", "--dataset", str(repo_dir)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_repo.returncode, EXIT_ERROR)

            # Validate without --config returns NOT_ACCEPTED (exit 3)
            val_rep, val_code = run_validate(dataset_dir=ds_dir, config_path=None)
            self.assertEqual(val_code, EXIT_NOT_ACCEPTED)
            self.assertEqual(val_rep["status"], "NOT_ACCEPTED")

            # CLI refuses --out inside git repo outside scripts/pose_eval/out/ without creating dirs
            bad_out = repo_dir / "should_not_exist_out"
            p_bad_out = subprocess.run(
                [
                    sys.executable,
                    str(POSE_EVAL_CLI),
                    "compare",
                    "--dataset",
                    str(ds_dir),
                    "--config",
                    str(cfg_path),
                    "--baseline",
                    "v1",
                    "--candidate",
                    "v2",
                    "--out",
                    str(bad_out),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_bad_out.returncode, EXIT_ERROR)
            self.assertFalse(bad_out.exists())

    def test_over_300_warning_ahash_warning_and_expected_skip_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds_dir = tmp / "large_ds"
            ds_dir.mkdir()
            cfg_path = _build_valid_golden_dataset(ds_dir, n_test=305)
            out_dir = tmp / "out"

            rep, code = run_compare(
                dataset_dir=ds_dir,
                config_path=cfg_path,
                baseline="v1",
                candidate="v2",
                out_dir=out_dir,
            )
            self.assertEqual(code, EXIT_ACCEPTED, msg=rep["not_accepted_reasons"])
            self.assertEqual(rep["status"], "ACCEPTED")
            self.assertTrue(any("305>300" in w for w in rep["warnings"]))
            # All expected_skip items in _build_valid_golden_dataset are unchanged -> passed!
            self.assertEqual(rep["version_summary"]["v2"]["passed"], 305)

            # Near-duplicate aHash test (two slightly different images with same 8x8 block pattern)
            small_dir = tmp / "ahash_ds"
            small_dir.mkdir()
            cfg_small = _build_valid_golden_dataset(small_dir, n_test=2)
            m = json.loads((small_dir / "manifest.json").read_text(encoding="utf-8"))
            # Copy item 0 pixels with a 1-pixel tiny tweak -> different SHA-256, identical 8x8 aHash
            orig0 = small_dir / m["items"][0]["original"]
            orig1 = small_dir / m["items"][1]["original"]
            from poseeval.png import decode_png
            d0 = decode_png(orig0)
            px = list(d0.pixels)
            px[0] = 0.0 if px[0] > 0.5 else 1.0
            encode_png(orig1, d0.width, d0.height, d0.channels, px)
            val_rep, _ = run_validate(dataset_dir=small_dir, config_path=cfg_small)
            self.assertEqual(len(val_rep["ahash_near_duplicates"]), 1)
            self.assertTrue(any("aHash" in w for w in val_rep["warnings"]))

    def test_non_synthetic_dataset_with_synthetic_embedding_model_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds_dir = tmp / "non_synth_emb_ds"
            ds_dir.mkdir()
            cfg_path = _build_valid_golden_dataset(ds_dir, n_test=100)

            manifest_path = ds_dir / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertNotIn("synthetic", manifest)

            item0 = manifest["items"][0]
            item0["embeddings"]["original"]["face"]["model"] = "synthetic-random-v0"
            item0["embeddings"]["candidates"]["v1"]["face"]["model"] = "synthetic-random-v0"
            item0["embeddings"]["candidates"]["v2"]["face"]["model"] = "synthetic-random-v0"
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            cmp_out = tmp / "cmp_out"
            rep, code = run_compare(
                dataset_dir=ds_dir,
                config_path=cfg_path,
                baseline="v1",
                candidate="v2",
                out_dir=cmp_out,
            )
            self.assertEqual(code, EXIT_NOT_ACCEPTED)
            self.assertEqual(rep["status"], "NOT_ACCEPTED")
            self.assertFalse(rep["synthetic"])
            self.assertIn("synthetic_embedding_model_in_dataset:1_items", rep["not_accepted_reasons"])
            self.assertEqual(
                {r["field"] for r in rep["synthetic_embedding_refs"]},
                {
                    "embeddings.original.face",
                    "embeddings.candidates.v1.face",
                    "embeddings.candidates.v2.face",
                },
            )
            cmp_md = (cmp_out / "report.md").read_text(encoding="utf-8")
            self.assertIn("未驗收原因", cmp_md)
            self.assertIn("synthetic_embedding_model_in_dataset:1_items", cmp_md)
            cmp_json = json.loads((cmp_out / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(len(cmp_json["synthetic_embedding_refs"]), 3)

            val_out = tmp / "val_out"
            val_rep, val_code = run_validate(
                dataset_dir=ds_dir,
                config_path=cfg_path,
                out_dir=val_out,
            )
            self.assertEqual(val_code, EXIT_NOT_ACCEPTED)
            self.assertEqual(val_rep["status"], "NOT_ACCEPTED")
            self.assertFalse(val_rep["synthetic"])
            self.assertIn("synthetic_embedding_model_in_dataset:1_items", val_rep["not_accepted_reasons"])
            self.assertEqual(len(val_rep["synthetic_embedding_refs"]), 3)
            val_md = (val_out / "validate_report.md").read_text(encoding="utf-8")
            self.assertIn("未驗收原因", val_md)
            self.assertIn("synthetic_embedding_model_in_dataset:1_items", val_md)
            val_json = json.loads((val_out / "validate_report.json").read_text(encoding="utf-8"))
            self.assertEqual(len(val_json["synthetic_embedding_refs"]), 3)

    def test_non_synthetic_dataset_with_synthetic_config_model_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds_dir = tmp / "non_synth_cfg_ds"
            ds_dir.mkdir()
            cfg_path = _build_valid_golden_dataset(ds_dir, n_test=100)

            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            cfg["models"]["face_embedding"]["name"] = "synthetic-random-v0"
            cfg_path.write_text(json.dumps(cfg), encoding="utf-8")

            cmp_out = tmp / "cmp_out"
            rep, code = run_compare(
                dataset_dir=ds_dir,
                config_path=cfg_path,
                baseline="v1",
                candidate="v2",
                out_dir=cmp_out,
            )
            self.assertEqual(code, EXIT_NOT_ACCEPTED)
            self.assertEqual(rep["status"], "NOT_ACCEPTED")
            self.assertFalse(rep["synthetic"])
            self.assertIn("synthetic_embedding_model_in_config:face_embedding", rep["not_accepted_reasons"])
            self.assertEqual(rep["synthetic_embedding_refs"], [])
            cmp_md = (cmp_out / "report.md").read_text(encoding="utf-8")
            self.assertIn("synthetic_embedding_model_in_config:face_embedding", cmp_md)

            val_out = tmp / "val_out"
            val_rep, val_code = run_validate(
                dataset_dir=ds_dir,
                config_path=cfg_path,
                out_dir=val_out,
            )
            self.assertEqual(val_code, EXIT_NOT_ACCEPTED)
            self.assertEqual(val_rep["status"], "NOT_ACCEPTED")
            self.assertIn("synthetic_embedding_model_in_config:face_embedding", val_rep["not_accepted_reasons"])
            val_md = (val_out / "validate_report.md").read_text(encoding="utf-8")
            self.assertIn("synthetic_embedding_model_in_config:face_embedding", val_md)

    def test_external_json_synthetic_embedding_and_clothing_config_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds_dir = tmp / "ext_json_synth_ds"
            ds_dir.mkdir()
            cfg_path = _build_valid_golden_dataset(ds_dir, n_test=100)

            manifest_path = ds_dir / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

            # Item 0: external JSON files for original & candidate face embeddings (with case/whitespace)
            ext_dir = ds_dir / "emb"
            ext_dir.mkdir()
            orig_face = dict(manifest["items"][0]["embeddings"]["original"]["face"])
            orig_face["model"] = "  SYNTHETIC-RANDOM-V0  "
            (ext_dir / "item0_orig_face.json").write_text(json.dumps(orig_face), encoding="utf-8")
            manifest["items"][0]["embeddings"]["original"]["face"] = "emb/item0_orig_face.json"

            v1_face = dict(manifest["items"][0]["embeddings"]["candidates"]["v1"]["face"])
            v1_face["model"] = "SYNTHETIC-RANDOM-V0"
            (ext_dir / "item0_v1_face.json").write_text(json.dumps(v1_face), encoding="utf-8")
            manifest["items"][0]["embeddings"]["candidates"]["v1"]["face"] = "emb/item0_v1_face.json"

            v2_face = dict(manifest["items"][0]["embeddings"]["candidates"]["v2"]["face"])
            v2_face["model"] = "SYNTHETIC-RANDOM-V0"
            (ext_dir / "item0_v2_face.json").write_text(json.dumps(v2_face), encoding="utf-8")
            manifest["items"][0]["embeddings"]["candidates"]["v2"]["face"] = "emb/item0_v2_face.json"

            # Item 1: synthetic clothing embedding across original & candidates (distinct second item)
            manifest["items"][1]["embeddings"]["original"]["clothing"]["model"] = "Synthetic-Random-V0"
            manifest["items"][1]["embeddings"]["candidates"]["v1"]["clothing"]["model"] = "Synthetic-Random-V0"
            manifest["items"][1]["embeddings"]["candidates"]["v2"]["clothing"]["model"] = "Synthetic-Random-V0"
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            cfg["models"]["clothing_embedding"]["name"] = " Synthetic-Random-v0 "
            cfg_path.write_text(json.dumps(cfg), encoding="utf-8")

            cmp_out = tmp / "cmp_out"
            rep, code = run_compare(
                dataset_dir=ds_dir,
                config_path=cfg_path,
                baseline="v1",
                candidate="v2",
                out_dir=cmp_out,
            )
            self.assertEqual(code, EXIT_NOT_ACCEPTED)
            self.assertEqual(rep["status"], "NOT_ACCEPTED")
            self.assertIn("synthetic_embedding_model_in_dataset:2_items", rep["not_accepted_reasons"])
            self.assertIn("synthetic_embedding_model_in_config:clothing_embedding", rep["not_accepted_reasons"])
            self.assertEqual(len(rep["synthetic_embedding_refs"]), 6)
            cmp_md = (cmp_out / "report.md").read_text(encoding="utf-8")
            self.assertIn("synthetic_embedding_model_in_dataset:2_items", cmp_md)
            self.assertIn("synthetic_embedding_model_in_config:clothing_embedding", cmp_md)

    def test_collect_acceptance_status_skips_malformed_config_models(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds_dir = tmp / "cfg_edge_ds"
            ds_dir.mkdir()
            cfg_path = _build_valid_golden_dataset(ds_dir, n_test=100)
            ds = load_dataset(ds_dir, decode_images=False)
            cfg = load_config(cfg_path)
            coverage = compute_scenario_coverage(ds.items, cfg.min_scenario_counts)

            for malformed_models in (
                None,
                ["not-a-dict"],
                {},
                {"face_embedding": "synthetic-random-v0", "clothing_embedding": {"name": 123}},
                {"face_embedding": {}, "clothing_embedding": None},
            ):
                cfg.models = malformed_models  # type: ignore[assignment]
                status, reasons, _ = _collect_acceptance_status(ds, cfg, coverage)
                self.assertEqual(status, "ACCEPTED", msg=f"Unexpected reasons for {malformed_models!r}: {reasons}")
                self.assertEqual(reasons, [])


if __name__ == "__main__":
    unittest.main()
