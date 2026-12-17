"""Tests for anonymous randomized A/B blind testing and unblinded scoring."""

from __future__ import annotations

import csv
import json
import math
import random
import re
import struct
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
import zlib
from pathlib import Path
from typing import Dict, List, Tuple

from poseeval.ab import (
    BALLOT_COLUMNS,
    make_ab_session,
    score_ab_session,
    two_sided_binomial_p_value,
    wilson_interval_95,
)
from poseeval.dataset import MODES, SCENARIOS, SCHEMA_VERSION, VETO_FIELDS, DatasetSecurityError
from poseeval.png import PNG_SIGNATURE, decode_png, encode_png_bytes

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


def _pack_png_with_text_chunk(
    width: int,
    height: int,
    channels: int,
    pixels: List[float],
    keyword: str,
    text_value: str,
) -> bytes:
    """Encode a PNG and inject an ancillary tEXt chunk before IEND."""
    base_bytes = encode_png_bytes(width, height, channels, pixels, bit_depth=8)
    # Strip trailing 12-byte IEND chunk
    assert base_bytes[-12:] == (
        b"\x00\x00\x00\x00IEND" + struct.pack(">I", zlib.crc32(b"IEND") & 0xFFFFFFFF)
    )
    chunk_data = keyword.encode("latin-1") + b"\x00" + text_value.encode("latin-1")
    chunk_type = b"tEXt"
    crc = zlib.crc32(chunk_type + chunk_data) & 0xFFFFFFFF
    text_chunk = (
        struct.pack(">I", len(chunk_data))
        + chunk_type
        + chunk_data
        + struct.pack(">I", crc)
    )
    return base_bytes[:-12] + text_chunk + base_bytes[-12:]


def _list_png_chunk_types(data: bytes) -> List[str]:
    assert data[:8] == PNG_SIGNATURE
    pos = 8
    chunks: List[str] = []
    while pos < len(data):
        length = struct.unpack_from(">I", data, pos)[0]
        ctype = data[pos + 4 : pos + 8].decode("ascii")
        chunks.append(ctype)
        pos += 12 + length
    return chunks


def _build_ab_fixture(
    root: Path,
    n_items: int,
    baseline_name: str = "v1",
    candidate_name: str = "v2",
    item_specs: List[Tuple[str, str, List[str], str]] = None,
    inject_secret_metadata: bool = False,
) -> Path:
    """Build a small valid dataset fixture in root with distinct baseline/candidate pixels."""
    w, h = 4, 4
    mask_px = [1.0] * (w * h)
    mask_px[0] = 0.0
    (root / "masks").mkdir(parents=True, exist_ok=True)
    (root / "masks" / "shared_mask.png").write_bytes(
        encode_png_bytes(w, h, 1, mask_px)
    )
    (root / "images").mkdir(parents=True, exist_ok=True)

    items = []
    for idx in range(n_items):
        if item_specs is not None:
            item_id, mode, scenarios, orig_stem = item_specs[idx]
        else:
            item_id = f"item_secret_{idx + 1:04d}"
            mode = MODES[idx % len(MODES)]
            scenarios = [SCENARIOS[idx % 4]]
            orig_stem = f"private_camera_roll_{idx + 1:04d}"

        # Deterministic distinct pixel values per role so tests can verify unblinding pixel-for-pixel.
        orig_val = ((idx * 3 + 10) % 200) / 255.0
        base_val = ((idx * 3 + 70) % 200) / 255.0
        cand_val = ((idx * 3 + 140) % 200) / 255.0

        orig_px = [orig_val, 0.2, 0.3] * (w * h)
        base_px = [base_val, 0.5, 0.2] * (w * h)
        cand_px = [cand_val, 0.8, 0.9] * (w * h)

        orig_rel = f"images/{orig_stem}_orig.png"
        base_rel = f"images/{orig_stem}_{baseline_name}.png"
        cand_rel = f"images/{orig_stem}_{candidate_name}.png"

        if inject_secret_metadata:
            (root / orig_rel).write_bytes(
                _pack_png_with_text_chunk(w, h, 3, orig_px, "Comment", f"orig_file:{orig_stem}:{item_id}")
            )
            (root / base_rel).write_bytes(
                _pack_png_with_text_chunk(w, h, 3, base_px, "Software", f"model:{baseline_name}:{item_id}")
            )
            (root / cand_rel).write_bytes(
                _pack_png_with_text_chunk(w, h, 3, cand_px, "Software", f"model:{candidate_name}:{item_id}")
            )
        else:
            (root / orig_rel).write_bytes(encode_png_bytes(w, h, 3, orig_px))
            (root / base_rel).write_bytes(encode_png_bytes(w, h, 3, base_px))
            (root / cand_rel).write_bytes(encode_png_bytes(w, h, 3, cand_px))

        items.append(
            {
                "id": item_id,
                "subject_group": f"anon_sg_leakcheck_{idx:04d}",
                "split": "test",
                "mode": mode,
                "scenarios": scenarios,
                "license": {
                    "source": "ab-unit-test",
                    "consent": True,
                    "license_id": f"LIC-{idx}",
                },
                "original": orig_rel,
                "candidates": {
                    baseline_name: base_rel,
                    candidate_name: cand_rel,
                },
                "preserve_mask": "masks/shared_mask.png",
                "keypoints": {
                    "original": {"body": _pose(2.0)},
                    "target": {"body": _pose(0.0)},
                    "candidates": {
                        baseline_name: {"body": _pose(1.0)},
                        candidate_name: {"body": _pose(0.1)},
                    },
                },
                "support_points": {
                    "original": {"left_foot": [6.5, 14.5], "right_foot": [9.5, 14.5]},
                    "candidates": {
                        baseline_name: {"left_foot": [6.5, 14.5], "right_foot": [9.5, 14.5]},
                        candidate_name: {"left_foot": [6.5, 14.5], "right_foot": [9.5, 14.5]},
                    },
                },
                "embeddings": {
                    "original": {
                        "face": {"model": "m", "dim": 2, "vector": [1.0, 0.0]},
                        "clothing": {"model": "m", "dim": 2, "vector": [1.0, 0.0]},
                    },
                    "candidates": {
                        baseline_name: {
                            "face": {"model": "m", "dim": 2, "vector": [0.99, 0.1]},
                            "clothing": {"model": "m", "dim": 2, "vector": [0.99, 0.1]},
                        },
                        candidate_name: {
                            "face": {"model": "m", "dim": 2, "vector": [0.999, 0.01]},
                            "clothing": {"model": "m", "dim": 2, "vector": [0.999, 0.01]},
                        },
                    },
                },
                "veto": {
                    baseline_name: {"source": "human", **{vf: "pass" for vf in VETO_FIELDS}},
                    candidate_name: {"source": "human", **{vf: "pass" for vf in VETO_FIELDS}},
                },
            }
        )

    manifest_path = root / "manifest.json"
    manifest_path.write_text(
        json.dumps({"schema_version": SCHEMA_VERSION, "items": items}),
        encoding="utf-8",
    )
    return root


class ABBlindTestSuite(unittest.TestCase):
    def test_same_seed_reproducible_and_different_seed_differs(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds = _build_ab_fixture(tmp / "ds", n_items=8)

            sess1 = tmp / "sess1"
            key1 = tmp / "key1"
            sess2 = tmp / "sess2"
            key2 = tmp / "key2"
            sess3 = tmp / "sess3"
            key3 = tmp / "key3"

            make_ab_session(ds, "v1", "v2", sess1, key1, seed=99)
            make_ab_session(ds, "v1", "v2", sess2, key2, seed="99")
            make_ab_session(ds, "v1", "v2", sess3, key3, seed=100)

            k1 = json.loads((key1 / "unblind_key.json").read_text(encoding="utf-8"))
            k2 = json.loads((key2 / "unblind_key.json").read_text(encoding="utf-8"))
            k3 = json.loads((key3 / "unblind_key.json").read_text(encoding="utf-8"))

            self.assertEqual(k1["seed"], 99)
            self.assertEqual(k2["seed"], 99)
            self.assertEqual(k1["seed_source"], "explicit")
            self.assertEqual(k2["seed_source"], "explicit")

            seq1 = [
                (p["order_index"], p["item_id"], p["left_version"], p["right_version"], p["swapped"])
                for p in k1["pairs"]
            ]
            seq2 = [
                (p["order_index"], p["item_id"], p["left_version"], p["right_version"], p["swapped"])
                for p in k2["pairs"]
            ]
            self.assertEqual(seq1, seq2)

            tokens1 = {p["pair_token"] for p in k1["pairs"]}
            tokens2 = {p["pair_token"] for p in k2["pairs"]}
            self.assertTrue(tokens1.isdisjoint(tokens2))

            # Match each order_index through its own token and verify identical PNG bytes
            by_order1 = {p["order_index"]: p["pair_token"] for p in k1["pairs"]}
            by_order2 = {p["order_index"]: p["pair_token"] for p in k2["pairs"]}
            for order_idx, tok1 in by_order1.items():
                tok2 = by_order2[order_idx]
                for fn in ("orig.png", "left.png", "right.png"):
                    self.assertEqual(
                        (sess1 / "pairs" / tok1 / fn).read_bytes(),
                        (sess2 / "pairs" / tok2 / fn).read_bytes(),
                    )

            seq1_id_swap = [(p["item_id"], p["swapped"]) for p in k1["pairs"]]
            seq3_id_swap = [(p["item_id"], p["swapped"]) for p in k3["pairs"]]
            self.assertNotEqual(seq1_id_swap, seq3_id_swap)

    def test_large_batch_left_right_balance(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds = _build_ab_fixture(tmp / "ds_200", n_items=200)
            sess = tmp / "session"
            key = tmp / "key"
            info = make_ab_session(ds, "v1", "v2", sess, key, seed=2026)

            self.assertEqual(info["total_pairs"], 200)
            left_cand = info["left_is_candidate_count"]
            left_base = info["left_is_baseline_count"]
            self.assertEqual(left_cand + left_base, 200)
            ratio = left_cand / 200.0
            self.assertGreaterEqual(ratio, 0.38)
            self.assertLessEqual(ratio, 0.62)

    def test_unblind_restores_correct_mapping_and_strips_png_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds = _build_ab_fixture(
                tmp / "ds",
                n_items=10,
                baseline_name="base_alpha",
                candidate_name="cand_beta",
                inject_secret_metadata=True,
            )
            sess = tmp / "session"
            key = tmp / "key"
            make_ab_session(ds, "base_alpha", "cand_beta", sess, key, seed=7)

            # Ensure unblind_key.json exists ONLY in KEY, never in SESSION
            self.assertTrue((key / "unblind_key.json").is_file())
            self.assertFalse((sess / "unblind_key.json").exists())

            key_data = json.loads((key / "unblind_key.json").read_text(encoding="utf-8"))
            manifest = json.loads((ds / "manifest.json").read_text(encoding="utf-8"))
            item_lookup = {it["id"]: it for it in manifest["items"]}

            ballot_rows: List[List[str]] = []
            for entry in key_data["pairs"]:
                tok = entry["pair_token"]
                pair_dir = sess / "pairs" / tok
                orig_bytes = (pair_dir / "orig.png").read_bytes()
                left_bytes = (pair_dir / "left.png").read_bytes()
                right_bytes = (pair_dir / "right.png").read_bytes()

                # Re-encoded PNGs must contain ONLY IHDR, IDAT, IEND (no tEXt metadata!)
                for raw_png in (orig_bytes, left_bytes, right_bytes):
                    self.assertEqual(_list_png_chunk_types(raw_png), ["IHDR", "IDAT", "IEND"])
                    self.assertNotIn(b"base_alpha", raw_png)
                    self.assertNotIn(b"cand_beta", raw_png)
                    self.assertNotIn(b"item_secret", raw_png)
                    self.assertNotIn(b"private_camera_roll", raw_png)

                # Decode pixels and verify left/right actually match the mapped versions
                it = item_lookup[entry["item_id"]]
                expected_orig = decode_png(ds / it["original"]).pixels
                expected_left = decode_png(ds / it["candidates"][entry["left_version"]]).pixels
                expected_right = decode_png(ds / it["candidates"][entry["right_version"]]).pixels

                self.assertEqual(decode_png(pair_dir / "orig.png").pixels, expected_orig)
                self.assertEqual(decode_png(pair_dir / "left.png").pixels, expected_left)
                self.assertEqual(decode_png(pair_dir / "right.png").pixels, expected_right)

                # Pick whichever side actually has cand_beta pixels (green channel ~0.8)
                left_px = decode_png(pair_dir / "left.png").pixels
                cand_is_left = abs(left_px[1] - 0.8) < 0.05
                choice = "left" if cand_is_left else "right"
                nl, nr = ("5", "2") if cand_is_left else ("2", "5")
                ballot_rows.append([tok, choice, nl, nr, "picked higher green channel"])

            scored_csv = tmp / "scored_ballot.csv"
            with scored_csv.open("w", encoding="utf-8", newline="") as fh:
                w = csv.writer(fh, lineterminator="\n")
                w.writerow(list(BALLOT_COLUMNS))
                w.writerows(ballot_rows)

            report = score_ab_session(
                ballots_path=scored_csv,
                key_path=key,
                dataset_dir=ds,
                out_dir=tmp / "score_out",
            )
            self.assertEqual(report["overall"]["candidate_wins"], 10)
            self.assertEqual(report["overall"]["baseline_wins"], 0)
            self.assertEqual(report["by_version"]["cand_beta"]["naturalness_mean"], 5.0)
            self.assertEqual(report["by_version"]["base_alpha"]["naturalness_mean"], 2.0)

    def test_session_has_zero_leakage_and_tokens_not_derived_from_ids(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            specs_a = [
                ("secret_item_alpha_1", "posture_correct", ["frontal"], "secret_photo_one"),
                ("secret_item_beta_2", "pose_optimize", ["sitting"], "secret_photo_two"),
                ("secret_item_gamma_3", "smart_beauty", ["profile"], "secret_photo_three"),
            ]
            specs_b = [
                ("completely_different_id_9", "posture_correct", ["frontal"], "other_img_x"),
                ("completely_different_id_8", "pose_optimize", ["sitting"], "other_img_y"),
                ("completely_different_id_7", "smart_beauty", ["profile"], "other_img_z"),
            ]
            ds_a = _build_ab_fixture(
                tmp / "ds_a",
                n_items=3,
                baseline_name="model_baseline_secret",
                candidate_name="model_candidate_secret",
                item_specs=specs_a,
            )
            ds_b = _build_ab_fixture(
                tmp / "ds_b",
                n_items=3,
                baseline_name="model_baseline_secret",
                candidate_name="model_candidate_secret",
                item_specs=specs_b,
            )

            sess_a = tmp / "sess_a"
            key_a = tmp / "key_a"
            sess_b = tmp / "sess_b"
            key_b = tmp / "key_b"

            long_seed = 123456789123456789
            make_ab_session(ds_a, "model_baseline_secret", "model_candidate_secret", sess_a, key_a, seed=long_seed)
            make_ab_session(ds_b, "model_baseline_secret", "model_candidate_secret", sess_b, key_b, seed=long_seed)

            # Swaps by order_index depend on seed, while random tokens must differ across runs
            ka = json.loads((key_a / "unblind_key.json").read_text(encoding="utf-8"))
            kb = json.loads((key_b / "unblind_key.json").read_text(encoding="utf-8"))
            ka_ordered = sorted(ka["pairs"], key=lambda p: p["order_index"])
            kb_ordered = sorted(kb["pairs"], key=lambda p: p["order_index"])
            self.assertEqual(
                [p["swapped"] for p in ka_ordered],
                [p["swapped"] for p in kb_ordered],
            )
            self.assertTrue(
                {p["pair_token"] for p in ka_ordered}.isdisjoint(
                    {p["pair_token"] for p in kb_ordered}
                )
            )

            # Verify zero leakage across EVERY path and file content in sess_a
            forbidden_substrings = [
                "model_baseline_secret",
                "model_candidate_secret",
                "secret_item_alpha_1",
                "secret_item_beta_2",
                "secret_item_gamma_3",
                "secret_photo_one",
                "secret_photo_two",
                "secret_photo_three",
                "anon_sg_leakcheck",
                "posture_correct",
                "pose_optimize",
                "smart_beauty",
                "unblind_key",
                "order_index",
                str(long_seed),
            ]
            for path in sess_a.rglob("*"):
                rel = str(path.relative_to(sess_a))
                for forb in forbidden_substrings:
                    self.assertNotIn(forb, rel, msg=f"Leaked {forb!r} in path {rel}")
                if path.is_file():
                    raw_bytes = path.read_bytes()
                    for forb in forbidden_substrings:
                        self.assertNotIn(
                            forb.encode("utf-8"),
                            raw_bytes,
                            msg=f"Leaked {forb!r} inside {rel}",
                        )

            html_text = (sess_a / "index.html").read_text(encoding="utf-8")
            self.assertNotIn("http://", html_text.lower())
            self.assertNotIn("https://", html_text.lower())

            with (sess_a / "ballot.csv").open("r", encoding="utf-8", newline="") as fh:
                reader = csv.reader(fh)
                header = next(reader)
                self.assertEqual(tuple(header), BALLOT_COLUMNS)

    def test_overlapping_key_session_and_repo_boundary_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds = _build_ab_fixture(tmp / "ds", n_items=3)

            # 1. Same directory
            same = tmp / "same_dir"
            with self.assertRaises(DatasetSecurityError):
                make_ab_session(ds, "v1", "v2", same, same, seed=1)
            self.assertFalse(same.exists())

            # 2. KEY inside SESSION
            sess = tmp / "parent_sess"
            key_inside = sess / "nested_key"
            with self.assertRaises(DatasetSecurityError):
                make_ab_session(ds, "v1", "v2", sess, key_inside, seed=1)
            self.assertFalse(sess.exists())

            # 3. SESSION inside KEY
            key_dir = tmp / "parent_key"
            sess_inside = key_dir / "nested_sess"
            with self.assertRaises(DatasetSecurityError):
                make_ab_session(ds, "v1", "v2", sess_inside, key_dir, seed=1)
            self.assertFalse(key_dir.exists())

            # 4. Inside fake git repo outside scripts/pose_eval/out/ -> rejected
            fake = tmp / "fake_repo"
            (fake / ".git").mkdir(parents=True)
            (fake / "scripts" / "pose_eval" / "out").mkdir(parents=True)

            bad_sess = fake / "scripts" / "forbidden_ab_sess"
            ok_key = tmp / "ok_key"
            with self.assertRaises(DatasetSecurityError):
                make_ab_session(ds, "v1", "v2", bad_sess, ok_key, seed=1)
            self.assertFalse(bad_sess.exists())
            self.assertFalse(ok_key.exists())

            ok_sess = tmp / "ok_sess"
            bad_key2 = fake / "scripts" / "forbidden_ab_key"
            with self.assertRaises(DatasetSecurityError):
                make_ab_session(ds, "v1", "v2", ok_sess, bad_key2, seed=1)
            self.assertFalse(ok_sess.exists())
            self.assertFalse(bad_key2.exists())

            # 5. Inside scripts/pose_eval/out/ (non-overlapping siblings) -> allowed
            out_base = fake / "scripts" / "pose_eval" / "out"
            make_ab_session(ds, "v1", "v2", out_base / "sess", out_base / "key", seed=1)
            self.assertTrue((out_base / "sess" / "index.html").is_file())
            self.assertTrue((out_base / "key" / "unblind_key.json").is_file())

            # 6. ab score --out inside fake git repo outside scripts/pose_eval/out/ -> rejected
            make_ab_session(ds, "v1", "v2", ok_sess, ok_key, seed=1)
            bad_score_out = fake / "scripts" / "forbidden_score_out"
            with self.assertRaises(DatasetSecurityError):
                score_ab_session(ok_sess, ok_key, ds, bad_score_out)
            self.assertFalse(bad_score_out.exists())

            # 7. CLI ab make rejects overlapping KEY and SESSION with exit code 1
            cli_overlap = tmp / "cli_overlap"
            p_overlap = subprocess.run(
                [
                    sys.executable,
                    str(POSE_EVAL_CLI),
                    "ab",
                    "make",
                    "--dataset",
                    str(ds),
                    "--baseline",
                    "v1",
                    "--candidate",
                    "v2",
                    "--out",
                    str(cli_overlap),
                    "--key-out",
                    str(cli_overlap / "key"),
                    "--seed",
                    "1",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_overlap.returncode, 1)
            self.assertFalse(cli_overlap.exists())

    def test_score_known_values_wilson_ci_naturalness_and_position_bias(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            # 12 items: 10 posture_correct/frontal, 2 pose_optimize/sitting
            specs = [
                (f"it_{i:02d}", "posture_correct", ["frontal"], f"p_{i:02d}")
                for i in range(10)
            ] + [
                (f"it_{i:02d}", "pose_optimize", ["sitting"], f"p_{i:02d}")
                for i in range(10, 12)
            ]
            ds = _build_ab_fixture(tmp / "ds", n_items=12, item_specs=specs)
            sess = tmp / "sess"
            key = tmp / "key"
            make_ab_session(ds, "v1", "v2", sess, key, seed=11)

            key_data = json.loads((key / "unblind_key.json").read_text(encoding="utf-8"))
            by_id = {p["item_id"]: p for p in key_data["pairs"]}

            def _side_for(entry: dict, target_ver: str) -> str:
                return "left" if entry["left_version"] == target_ver else "right"

            def _nat_pair(entry: dict, base_score: str, cand_score: str) -> Tuple[str, str]:
                if entry["left_version"] == "v2":
                    return cand_score, base_score
                return base_score, cand_score

            # For posture_correct/frontal (10 items):
            #   6 candidate wins (v2), 1 baseline win (v1), 1 tie, 1 both_bad, 1 explicit invalid
            # Naturalness: v2 gets [5, 5, 4, 4, 4, 4, 3, 3, 1] -> 9 ratings, sum=33, mean=33/9=3.6667 (item 9 is explicit invalid so excluded!)
            #              v1 gets [2, 2, 2, 2, 2, 2, 4, 3] (item 8 both_bad leaves v1 blank) -> 8 ratings, sum=19, mean=19/8=2.375
            rows: List[List[str]] = []
            for i in range(6):
                e = by_id[f"it_{i:02d}"]
                nl, nr = _nat_pair(e, "2", "5" if i < 2 else "4")
                rows.append([e["pair_token"], _side_for(e, "v2"), nl, nr, ""])
            # it_06 -> v1 wins
            e6 = by_id["it_06"]
            nl, nr = _nat_pair(e6, "4", "3")
            rows.append([e6["pair_token"], _side_for(e6, "v1"), nl, nr, ""])
            # it_07 -> tie
            e7 = by_id["it_07"]
            nl, nr = _nat_pair(e7, "3", "3")
            rows.append([e7["pair_token"], "tie", nl, nr, ""])
            # it_08 -> both_bad (v1 naturalness blank, v2 naturalness=1)
            e8 = by_id["it_08"]
            nl, nr = _nat_pair(e8, "", "1")
            rows.append([e8["pair_token"], "both_bad", nl, nr, "artifacts"])
            # it_09 -> explicit invalid (naturalness must NOT be counted!)
            e9 = by_id["it_09"]
            nl, nr = _nat_pair(e9, "5", "5")
            rows.append([e9["pair_token"], "invalid", nl, nr, "corrupt crop"])

            # For pose_optimize/sitting (2 items): both candidate wins
            for i in (10, 11):
                e = by_id[f"it_{i:02d}"]
                nl, nr = _nat_pair(e, "2", "5")
                rows.append([e["pair_token"], _side_for(e, "v2"), nl, nr, ""])

            ballots_file = tmp / "scored.csv"
            with ballots_file.open("w", encoding="utf-8", newline="") as fh:
                w = csv.writer(fh, lineterminator="\n")
                w.writerow(list(BALLOT_COLUMNS))
                w.writerows(rows)

            out_dir = tmp / "out"
            rep = score_ab_session(ballots_file, key, ds, out_dir)

            # Overall: 12 total -> cand=8, base=1, tie=1, both_bad=1, invalid=1
            ov = rep["overall"]
            self.assertEqual(ov["n_total"], 12)
            self.assertEqual(ov["n_valid"], 11)
            self.assertEqual(ov["candidate_wins"], 8)
            self.assertEqual(ov["baseline_wins"], 1)
            self.assertEqual(ov["ties"], 1)
            self.assertEqual(ov["both_bad"], 1)
            self.assertEqual(ov["invalid"], 1)
            self.assertAlmostEqual(ov["candidate_win_rate"], 8.0 / 12.0, places=9)

            # Check stratified row (v2, posture_correct, frontal)
            vms = {
                (r["version"], r["mode"], r["scenario"]): r
                for r in rep["by_version_mode_scenario"]
            }
            v2_pf = vms[("v2", "posture_correct", "frontal")]
            self.assertEqual(v2_pf["n_total"], 10)
            self.assertEqual(v2_pf["wins"], 6)
            self.assertEqual(v2_pf["losses"], 1)
            self.assertEqual(v2_pf["ties"], 1)
            self.assertEqual(v2_pf["both_bad"], 1)
            self.assertEqual(v2_pf["invalid"], 1)
            self.assertAlmostEqual(v2_pf["win_rate"], 0.6, places=9)
            self.assertAlmostEqual(v2_pf["win_rate_valid"], 6.0 / 9.0, places=9)
            self.assertAlmostEqual(v2_pf["win_rate_decisive"], 6.0 / 7.0, places=9)
            self.assertAlmostEqual(v2_pf["tie_rate"], 0.1, places=9)
            self.assertAlmostEqual(v2_pf["both_bad_rate"], 0.1, places=9)
            self.assertAlmostEqual(v2_pf["invalid_rate"], 0.1, places=9)

            exp_lo, exp_hi = wilson_interval_95(6, 10)
            self.assertAlmostEqual(v2_pf["win_rate_ci95"][0], exp_lo, places=9)
            self.assertAlmostEqual(v2_pf["win_rate_ci95"][1], exp_hi, places=9)

            self.assertEqual(v2_pf["naturalness_n"], 9)
            self.assertAlmostEqual(v2_pf["naturalness_mean"], 33.0 / 9.0, places=9)

            v1_pf = vms[("v1", "posture_correct", "frontal")]
            self.assertEqual(v1_pf["naturalness_n"], 8)
            self.assertAlmostEqual(v1_pf["naturalness_mean"], 19.0 / 8.0, places=9)

            # Check report files and non-acceptance disclaimer
            self.assertTrue((out_dir / "ab_report.json").is_file())
            md_text = (out_dir / "ab_report.md").read_text(encoding="utf-8")
            self.assertIn("盲測工具跑通不等於真人自然度驗收", md_text)

            # Now simulate extreme left position bias (all 12 choose "left") -> bias_detected=True
            bias_rows = [[e["pair_token"], "left", "4", "3", ""] for e in key_data["pairs"]]
            bias_csv = tmp / "bias.csv"
            with bias_csv.open("w", encoding="utf-8", newline="") as fh:
                w = csv.writer(fh, lineterminator="\n")
                w.writerow(list(BALLOT_COLUMNS))
                w.writerows(bias_rows)
            bias_rep = score_ab_session(bias_csv, key, ds, tmp / "bias_out")
            pb = bias_rep["position_bias"]
            self.assertEqual(pb["chose_left_count"], 12)
            self.assertEqual(pb["chose_right_count"], 0)
            self.assertTrue(pb["bias_detected"])
            self.assertAlmostEqual(
                pb["binomial_p_value_two_sided"],
                two_sided_binomial_p_value(12, 12, 0.5),
                places=9,
            )
            self.assertLess(pb["binomial_p_value_two_sided"], 0.001)

    def test_abnormal_ballots_counted_invalid_never_win(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds = _build_ab_fixture(tmp / "ds", n_items=8)
            sess = tmp / "sess"
            key = tmp / "key"
            make_ab_session(ds, "v1", "v2", sess, key, seed=314)

            key_data = json.loads((key / "unblind_key.json").read_text(encoding="utf-8"))
            pairs = key_data["pairs"]

            # Row 0 (pairs[0]): valid candidate win (v2=4, v1=3)
            e0 = pairs[0]
            e0_cand = "left" if e0["left_version"] == "v2" else "right"
            e0_nl, e0_nr = ("4", "3") if e0["left_version"] == "v2" else ("3", "4")

            # Abnormal rows that MUST ALL be invalid and MUST NOT count as wins:
            # 1) illegal choice ("winner")
            # 2) naturalness_left = 0 (out of range < 1) even though choice="left"
            # 3) naturalness_right = 6 (out of range > 5) even though choice="right"
            # 4) naturalness_left = 3.5 (non-integer) even though choice="left"
            # 5) unknown token not in key even though choice="left"
            # 6) duplicate pair_token (pairs[5] appears twice with "left" and "right")
            # 7) empty pair_token
            # 8) malformed row with extra column
            # Note: pairs[6] and pairs[7] are intentionally omitted to test completeness tracking.
            abnormal_lines = [
                ",".join(BALLOT_COLUMNS),
                f"{e0['pair_token']},{e0_cand},{e0_nl},{e0_nr},valid row",
                f"{pairs[1]['pair_token']},winner,4,3,illegal choice",
                f"{pairs[2]['pair_token']},left,0,3,nat left too low",
                f"{pairs[3]['pair_token']},right,3,6,nat right too high",
                f"{pairs[4]['pair_token']},left,3.5,4,float nat",
                "nonexistent_token_999,left,5,2,unknown token",
                f"{pairs[5]['pair_token']},left,4,3,dup 1",
                f"{pairs[5]['pair_token']},right,3,4,dup 2",
                ",left,4,3,empty token",
                f"{pairs[6]['pair_token']},left,4,3,note,extra_col",
            ]
            ballot_file = tmp / "abnormal.csv"
            ballot_file.write_text("\n".join(abnormal_lines) + "\n", encoding="utf-8")

            rep = score_ab_session(ballot_file, key, ds, tmp / "ab_out")
            ov = rep["overall"]
            self.assertEqual(ov["n_total"], 10)
            self.assertEqual(ov["n_valid"], 1)
            self.assertEqual(ov["candidate_wins"], 1)
            self.assertEqual(ov["baseline_wins"], 0)
            self.assertEqual(ov["ties"], 0)
            self.assertEqual(ov["both_bad"], 0)
            self.assertEqual(ov["invalid"], 9)
            self.assertAlmostEqual(ov["invalid_rate"], 0.9, places=9)

            by_reason = rep["invalid_ballots"]["by_reason"]
            self.assertEqual(by_reason.get("invalid_choice"), 1)
            self.assertEqual(by_reason.get("naturalness_out_of_range_left"), 1)
            self.assertEqual(by_reason.get("naturalness_out_of_range_right"), 1)
            self.assertEqual(by_reason.get("invalid_naturalness_left"), 1)
            self.assertEqual(by_reason.get("unknown_token"), 1)
            self.assertEqual(by_reason.get("duplicate_pair_token"), 2)
            self.assertEqual(by_reason.get("empty_pair_token"), 1)
            self.assertEqual(by_reason.get("malformed_csv_extra_columns"), 1)

            # Naturalness must ONLY count the 1 valid row (e0)
            self.assertEqual(rep["by_version"]["v2"]["naturalness_n"], 1)
            self.assertEqual(rep["by_version"]["v2"]["naturalness_mean"], 4.0)
            self.assertEqual(rep["by_version"]["v1"]["naturalness_n"], 1)
            self.assertEqual(rep["by_version"]["v1"]["naturalness_mean"], 3.0)

            # pairs[7] is missing from ballots
            self.assertFalse(rep["completeness"]["coverage_complete"])
            self.assertEqual(rep["completeness"]["missing_pair_tokens"], [pairs[7]["pair_token"]])

            # Missing required header column must fail loudly
            bad_header = tmp / "bad_header.csv"
            bad_header.write_text("pair_token,choice\nabc,left\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                score_ab_session(bad_header, key, ds, tmp / "bad_out")

    def test_cli_end_to_end_synth_ab_make_and_score(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds_dir = tmp / "synth_ds"
            sess_dir = tmp / "ab_sess"
            key_dir = tmp / "ab_key"
            out_dir = tmp / "ab_score_out"

            p_synth = subprocess.run(
                [sys.executable, str(POSE_EVAL_CLI), "synth", "--out", str(ds_dir), "--n", "12", "--seed", "42"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_synth.returncode, 0, msg=p_synth.stderr)

            p_make = subprocess.run(
                [
                    sys.executable,
                    str(POSE_EVAL_CLI),
                    "ab",
                    "make",
                    "--dataset",
                    str(ds_dir),
                    "--baseline",
                    "v1",
                    "--candidate",
                    "v2",
                    "--out",
                    str(sess_dir),
                    "--key-out",
                    str(key_dir),
                    "--seed",
                    "123",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_make.returncode, 0, msg=p_make.stderr)
            self.assertIn("Warning:", p_make.stderr)
            make_info = json.loads(p_make.stdout)
            self.assertNotIn("seed", make_info)
            self.assertEqual(make_info["seed_source"], "explicit")
            self.assertEqual(make_info["total_pairs"], 12)
            self.assertTrue(make_info["synthetic"])

            # Fill ballot.csv deterministically
            with (sess_dir / "ballot.csv").open("r", encoding="utf-8", newline="") as fh:
                rows = list(csv.DictReader(fh))
            scored_csv = tmp / "filled_ballot.csv"
            with scored_csv.open("w", encoding="utf-8", newline="") as fh:
                w = csv.writer(fh, lineterminator="\n")
                w.writerow(list(BALLOT_COLUMNS))
                for idx, row in enumerate(rows):
                    choice = "left" if idx % 2 == 0 else "right"
                    w.writerow([row["pair_token"], choice, "4", "4", "cli test"])

            p_score = subprocess.run(
                [
                    sys.executable,
                    str(POSE_EVAL_CLI),
                    "ab",
                    "score",
                    "--ballots",
                    str(scored_csv),
                    "--key",
                    str(key_dir),
                    "--dataset",
                    str(ds_dir),
                    "--out",
                    str(out_dir),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_score.returncode, 0, msg=p_score.stderr)
            score_summary = json.loads(p_score.stdout)
            self.assertTrue(score_summary["synthetic"])
            self.assertEqual(score_summary["overall"]["n_total"], 12)
            self.assertTrue((out_dir / "ab_report.json").is_file())
            self.assertIn("SYNTHETIC DATA", (out_dir / "ab_report.md").read_text(encoding="utf-8"))

    def test_tokens_not_reproducible_from_seed_and_swaps_not_inferable(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds = _build_ab_fixture(tmp / "ds_200", n_items=200)
            sess = tmp / "session"
            key = tmp / "key"
            make_ab_session(ds, "v1", "v2", sess, key, seed=2026)

            key_data = json.loads((key / "unblind_key.json").read_text(encoding="utf-8"))
            key_by_token = {p["pair_token"]: p for p in key_data["pairs"]}
            actual_tokens = set(key_by_token.keys())
            self.assertEqual(len(actual_tokens), 200)

            # (a) Reconstruct the old seeded PRNG vulnerability and ensure zero tokens match
            r_legacy = random.Random(2026)
            dummy = list(range(200))
            r_legacy.shuffle(dummy)
            legacy_tokens = set()
            for _ in dummy:
                tok = f"{r_legacy.getrandbits(80):020x}"
                while tok in legacy_tokens:
                    tok = f"{r_legacy.getrandbits(80):020x}"
                legacy_tokens.add(tok)
                _ = r_legacy.getrandbits(1)
            self.assertTrue(legacy_tokens.isdisjoint(actual_tokens))
            for tok in legacy_tokens:
                self.assertFalse((sess / "pairs" / tok).exists())

            # (b) ballot.csv and index.html order MUST equal sorted(tokens), not order_index
            with (sess / "ballot.csv").open("r", encoding="utf-8", newline="") as fh:
                ballot_tokens = [row["pair_token"] for row in csv.DictReader(fh)]
            expected_sorted = sorted(actual_tokens)
            self.assertEqual(len(ballot_tokens), 200)
            self.assertEqual(ballot_tokens, expected_sorted)
            self.assertTrue(
                all(len(t) == 20 and all(c in "0123456789abcdef" for c in t) for t in ballot_tokens)
            )

            html_text = (sess / "index.html").read_text(encoding="utf-8")
            m = re.search(r"var TOKENS = (\[[^\n]*?\]);", html_text)
            self.assertIsNotNone(m)
            html_tokens = json.loads(m.group(1))
            self.assertEqual(html_tokens, ballot_tokens)
            self.assertEqual(html_tokens, expected_sorted)

            # (c) An attacker who knows the seed still cannot infer ballot row swapped flags
            attacker_rng = random.Random(2026)
            attacker_list = list(range(200))
            attacker_rng.shuffle(attacker_list)
            attacker_guesses = [bool(attacker_rng.getrandbits(1)) for _ in range(200)]
            actual_ballot_swapped = [key_by_token[tok]["swapped"] for tok in ballot_tokens]
            hits = sum(
                1 for guess, truth in zip(attacker_guesses, actual_ballot_swapped) if guess == truth
            )
            self.assertLess(hits / 200.0, 0.75)

            # (d) Replacing secrets.token_hex does not change the swapped sequence for the same seed
            ds_stub = _build_ab_fixture(tmp / "ds_stub", n_items=12)
            swaps_by_run = []
            tokens_by_run = []
            for prefix in ("aaaa", "bbbb"):
                counter = {"n": 0}

                def _stub_token_hex(
                    nbytes: int = 10, _p: str = prefix, _c: Dict[str, int] = counter
                ) -> str:
                    _c["n"] += 1
                    return f"{_p}{_c['n']:016x}"[: nbytes * 2]

                s_dir = tmp / f"stub_sess_{prefix}"
                k_dir = tmp / f"stub_key_{prefix}"
                with unittest.mock.patch(
                    "poseeval.ab.secrets.token_hex", side_effect=_stub_token_hex
                ):
                    make_ab_session(ds_stub, "v1", "v2", s_dir, k_dir, seed=2026)

                kd = json.loads((k_dir / "unblind_key.json").read_text(encoding="utf-8"))
                ordered = sorted(kd["pairs"], key=lambda p: p["order_index"])
                swaps_by_run.append(
                    [(p["order_index"], p["item_id"], p["swapped"]) for p in ordered]
                )
                tokens_by_run.append([p["pair_token"] for p in ordered])

            self.assertEqual(swaps_by_run[0], swaps_by_run[1])
            self.assertNotEqual(tokens_by_run[0], tokens_by_run[1])

    def test_default_seed_is_auto_high_entropy_and_only_in_key(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            ds = _build_ab_fixture(tmp / "ds", n_items=6)

            sess1 = tmp / "sess1"
            key1 = tmp / "key1"
            sess2 = tmp / "sess2"
            key2 = tmp / "key2"

            info1 = make_ab_session(ds, "v1", "v2", sess1, key1)
            info2 = make_ab_session(ds, "v1", "v2", sess2, key2)

            for info, key_dir in ((info1, key1), (info2, key2)):
                self.assertNotIn("seed", info)
                self.assertEqual(info["seed_source"], "auto")
                self.assertEqual(info["seed_recorded_in"], str(key_dir / "unblind_key.json"))

            k1 = json.loads((key1 / "unblind_key.json").read_text(encoding="utf-8"))
            k2 = json.loads((key2 / "unblind_key.json").read_text(encoding="utf-8"))

            for k_data in (k1, k2):
                self.assertIsInstance(k_data["seed"], int)
                self.assertNotIsInstance(k_data["seed"], bool)
                self.assertGreaterEqual(k_data["seed"], 2**64)
                self.assertEqual(k_data["seed_source"], "auto")
            self.assertNotEqual(k1["seed"], k2["seed"])

            for s_dir, seed_val in ((sess1, k1["seed"]), (sess2, k2["seed"])):
                seed_str = str(seed_val)
                seed_bytes = seed_str.encode("utf-8")
                for p in s_dir.rglob("*"):
                    self.assertNotIn(seed_str, str(p.relative_to(s_dir)))
                    if p.is_file():
                        self.assertNotIn(seed_bytes, p.read_bytes())

            # CLI ab make without --seed: exit 0, stdout never exposes seed, stderr has no explicit-seed warning
            cli_sess = tmp / "cli_sess"
            cli_key = tmp / "cli_key"
            proc = subprocess.run(
                [
                    sys.executable,
                    str(POSE_EVAL_CLI),
                    "ab",
                    "make",
                    "--dataset",
                    str(ds),
                    "--baseline",
                    "v1",
                    "--candidate",
                    "v2",
                    "--out",
                    str(cli_sess),
                    "--key-out",
                    str(cli_key),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
            self.assertEqual(proc.stderr, "")
            cli_info = json.loads(proc.stdout)
            self.assertNotIn("seed", cli_info)
            self.assertEqual(cli_info["seed_source"], "auto")

            cli_k = json.loads((cli_key / "unblind_key.json").read_text(encoding="utf-8"))
            self.assertIsInstance(cli_k["seed"], int)
            self.assertGreaterEqual(cli_k["seed"], 2**64)
            self.assertEqual(cli_k["seed_source"], "auto")
            self.assertNotIn(str(cli_k["seed"]), proc.stdout)
            self.assertNotIn(str(cli_k["seed"]), proc.stderr)
            cli_seed_str = str(cli_k["seed"])
            cli_seed_bytes = cli_seed_str.encode("utf-8")
            for p in cli_sess.rglob("*"):
                self.assertNotIn(cli_seed_str, str(p.relative_to(cli_sess)))
                if p.is_file():
                    self.assertNotIn(cli_seed_bytes, p.read_bytes())


if __name__ == "__main__":
    unittest.main()
