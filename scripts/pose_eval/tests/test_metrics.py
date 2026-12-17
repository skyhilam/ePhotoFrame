"""Tests for metrics: bg_psnr, cosine, PCK/OKS, support drift, and color_only."""

from __future__ import annotations

import math
import unittest

from poseeval.dataset import EmbeddingRecord
from poseeval.metrics import (
    COCO_SIGMAS,
    PSNR_CEILING,
    compute_bg_psnr,
    compute_embedding_cosine,
    compute_image_region_metrics,
    compute_oks,
    compute_pck,
    compute_support_drift,
)
from poseeval.png import DecodedImage


def _make_img(w: int, h: int, ch: int, pixels: list) -> DecodedImage:
    return DecodedImage(
        width=w,
        height=h,
        channels=ch,
        bit_depth=8,
        color_type={1: 0, 3: 2, 4: 6}[ch],
        pixels=tuple(pixels),
    )


def _sample_coco17(offset_upper: float = 0.0) -> list:
    base = [
        (50.0, 10.0, 2),  # 0 nose
        (48.0, 8.0, 2),   # 1 l_eye
        (52.0, 8.0, 2),   # 2 r_eye
        (46.0, 10.0, 2),  # 3 l_ear
        (54.0, 10.0, 2),  # 4 r_ear
        (40.0, 20.0, 2),  # 5 l_shoulder
        (60.0, 20.0, 2),  # 6 r_shoulder
        (35.0, 35.0, 2),  # 7 l_elbow
        (65.0, 35.0, 2),  # 8 r_elbow
        (32.0, 50.0, 2),  # 9 l_wrist
        (68.0, 50.0, 2),  # 10 r_wrist
        (42.0, 60.0, 2),  # 11 l_hip -> torso_scale = |20 - 60| = 40.0
        (58.0, 60.0, 2),  # 12 r_hip
        (42.0, 80.0, 2),  # 13 l_knee
        (58.0, 80.0, 2),  # 14 r_knee
        (42.0, 100.0, 2), # 15 l_ankle
        (58.0, 100.0, 2), # 16 r_ankle
    ]
    out = []
    for i, (x, y, v) in enumerate(base):
        if i <= 10:
            out.append((x + offset_upper, y, v))
        else:
            out.append((x, y, v))
    return out


class MetricsTests(unittest.TestCase):
    def test_bg_psnr_known_value_and_person_region_isolation(self) -> None:
        # 4x2 RGB image: top row is preserve_mask=1 (bg), bottom row is preserve_mask=0 (person)
        orig_px = [0.2, 0.2, 0.2] * 4 + [0.5, 0.5, 0.5] * 4
        # Background pixels differ by 0.1 everywhere -> MSE = 0.01 -> PSNR = 10*log10(1/0.01) = 20.0 dB
        # Person pixels are drastically modified (0.5 -> 1.0), must NOT affect bg_psnr!
        cand_px = [0.3, 0.3, 0.3] * 4 + [1.0, 0.0, 1.0] * 4
        mask_px = [1.0] * 4 + [0.0] * 4

        orig = _make_img(4, 2, 3, orig_px)
        cand = _make_img(4, 2, 3, cand_px)
        mask = _make_img(4, 2, 1, mask_px)

        res = compute_bg_psnr(orig, cand, mask, min_mask_pixels=4)
        self.assertEqual(res.status, "valid")
        self.assertIsNotNone(res.value)
        assert res.value is not None
        self.assertAlmostEqual(res.value, 20.0, places=6)

        # Identical background pixels (even with person modified) -> PSNR ceiling
        cand_same_bg = _make_img(4, 2, 3, [0.2, 0.2, 0.2] * 4 + [0.9, 0.1, 0.1] * 4)
        res_same = compute_bg_psnr(orig, cand_same_bg, mask, min_mask_pixels=4)
        self.assertEqual(res_same.status, "valid")
        self.assertEqual(res_same.value, PSNR_CEILING)

    def test_bg_psnr_size_mismatch_and_empty_mask_invalid(self) -> None:
        orig = _make_img(4, 2, 3, [0.5] * 24)
        cand_bad_size = _make_img(3, 2, 3, [0.5] * 18)
        mask_ok = _make_img(4, 2, 1, [1.0] * 8)

        res_dim = compute_bg_psnr(orig, cand_bad_size, mask_ok, min_mask_pixels=1)
        self.assertEqual(res_dim.status, "invalid")
        self.assertIsNone(res_dim.value)

        mask_empty = _make_img(4, 2, 1, [0.0] * 8)
        res_empty = compute_bg_psnr(orig, orig, mask_empty, min_mask_pixels=1)
        self.assertEqual(res_empty.status, "invalid")

        mask_too_small = _make_img(4, 2, 1, [1.0, 1.0] + [0.0] * 6)
        res_small = compute_bg_psnr(orig, orig, mask_too_small, min_mask_pixels=4)
        self.assertEqual(res_small.status, "invalid")

    def test_embedding_cosine_valid_and_invalid_cases(self) -> None:
        e_orig = EmbeddingRecord(model="m1", dim=3, vector=[1.0, 0.0, 0.0])
        e_cand = EmbeddingRecord(model="m1", dim=3, vector=[0.0, 1.0, 0.0])
        res_ortho = compute_embedding_cosine(e_orig, e_cand, "face")
        self.assertEqual(res_ortho.status, "valid")
        self.assertAlmostEqual(res_ortho.value or 0.0, 0.0, places=6)

        e_cand_45 = EmbeddingRecord(model="m1", dim=3, vector=[1.0, 1.0, 0.0])
        res_45 = compute_embedding_cosine(e_orig, e_cand_45, "face")
        self.assertEqual(res_45.status, "valid")
        self.assertAlmostEqual(res_45.value or 0.0, 1.0 / math.sqrt(2.0), places=6)

        # NaN
        res_nan = compute_embedding_cosine(
            e_orig, EmbeddingRecord(model="m1", dim=3, vector=[float("nan"), 1.0, 0.0]), "face"
        )
        self.assertEqual(res_nan.status, "invalid")

        # Inf
        res_inf = compute_embedding_cosine(
            e_orig, EmbeddingRecord(model="m1", dim=3, vector=[float("inf"), 1.0, 0.0]), "face"
        )
        self.assertEqual(res_inf.status, "invalid")

        # Zero vector
        res_zero = compute_embedding_cosine(
            e_orig, EmbeddingRecord(model="m1", dim=3, vector=[0.0, 0.0, 0.0]), "face"
        )
        self.assertEqual(res_zero.status, "invalid")

        # Dim mismatch
        res_dim = compute_embedding_cosine(
            e_orig, EmbeddingRecord(model="m1", dim=4, vector=[1.0, 0.0, 0.0, 0.0]), "face"
        )
        self.assertEqual(res_dim.status, "invalid")

        # Length != declared dim
        res_len = compute_embedding_cosine(
            e_orig, EmbeddingRecord(model="m1", dim=3, vector=[1.0, 0.0]), "face"
        )
        self.assertEqual(res_len.status, "invalid")

        # Model mismatch
        res_model = compute_embedding_cosine(
            e_orig, EmbeddingRecord(model="m2", dim=3, vector=[1.0, 0.0, 0.0]), "face"
        )
        self.assertEqual(res_model.status, "invalid")

        # Missing
        res_missing = compute_embedding_cosine(
            e_orig, EmbeddingRecord(model=None, dim=None, vector=None, missing=True), "face"
        )
        self.assertEqual(res_missing.status, "missing")

    def test_pck_oks_known_values_and_improvement(self) -> None:
        target = _sample_coco17(offset_upper=0.0)
        # Torso scale = |20 - 60| = 40.0 -> PCK@0.2 thresh = 8.0 px
        # Shift upper 11 joints by 10.0 px (> 8.0 px) -> lower 6 joints match (6/17), upper 11 miss
        orig = _sample_coco17(offset_upper=10.0)
        # Shift upper 11 joints by 4.0 px (<= 8.0 px) -> all 17 match (17/17 = 1.0)
        cand = _sample_coco17(offset_upper=4.0)

        pck_o = compute_pck(orig, target, alpha=0.2)
        pck_c = compute_pck(cand, target, alpha=0.2)
        self.assertEqual(pck_o.status, "valid")
        self.assertEqual(pck_c.status, "valid")
        self.assertAlmostEqual(pck_o.value or 0.0, 6.0 / 17.0, places=6)
        self.assertAlmostEqual(pck_c.value or 0.0, 1.0, places=6)
        self.assertGreater((pck_c.value or 0.0) - (pck_o.value or 0.0), 0.6)

        # Known OKS with explicit person_area = 1000.0
        area = 1000.0
        oks_exact = compute_oks(target, target, person_area=area)
        self.assertAlmostEqual(oks_exact.value or 0.0, 1.0, places=6)

        expected_cand_terms = []
        for idx in range(17):
            d_sq = (4.0 ** 2) if idx <= 10 else 0.0
            var = (2.0 * COCO_SIGMAS[idx]) ** 2
            expected_cand_terms.append(math.exp(-d_sq / (2.0 * area * var)))
        expected_oks_cand = sum(expected_cand_terms) / 17.0

        oks_o = compute_oks(orig, target, person_area=area)
        oks_c = compute_oks(cand, target, person_area=area)
        self.assertAlmostEqual(oks_c.value or 0.0, expected_oks_cand, places=6)
        self.assertGreater((oks_c.value or 0.0) - (oks_o.value or 0.0), 0.0)

    def test_support_drift_normalized_by_person_height(self) -> None:
        sp_orig = {"left_foot": (20.0, 100.0, 2), "right_foot": (40.0, 100.0, 2)}
        sp_cand = {"left_foot": (23.0, 104.0, 2), "right_foot": (40.0, 100.0, 2)}  # 5px drift on left foot
        drift, mean_drift = compute_support_drift(sp_orig, sp_cand, person_height=100.0)
        self.assertEqual(drift.status, "valid")
        self.assertAlmostEqual(drift.value or 0.0, 0.05, places=6)
        self.assertAlmostEqual(mean_drift or 0.0, 0.025, places=6)

    def test_color_only_detection(self) -> None:
        # 4x2 image: top row bg (unchanged), bottom row textured person pixels shifted linearly
        orig_px = [0.5, 0.5, 0.5] * 4 + [0.1, 0.2, 0.3, 0.2, 0.3, 0.4, 0.4, 0.5, 0.6, 0.5, 0.6, 0.7]
        cand_px = [0.5, 0.5, 0.5] * 4 + [
            v * 0.6 + 0.25 for v in [0.1, 0.2, 0.3, 0.2, 0.3, 0.4, 0.4, 0.5, 0.6, 0.5, 0.6, 0.7]
        ]
        mask_px = [1.0] * 4 + [0.0] * 4

        res = compute_image_region_metrics(
            _make_img(4, 2, 3, orig_px),
            _make_img(4, 2, 3, cand_px),
            _make_img(4, 2, 1, mask_px),
            min_mask_pixels=1,
        )
        self.assertGreater(res["person_raw_rmse"], 0.05)
        self.assertAlmostEqual(res["person_norm_residual"], 0.0, places=5)

        # If person pixels actually rearrange spatially instead of uniform color transform -> high norm residual
        cand_moved_px = [0.5, 0.5, 0.5] * 4 + [0.5, 0.6, 0.7, 0.4, 0.5, 0.6, 0.1, 0.2, 0.3, 0.2, 0.3, 0.4]
        res_moved = compute_image_region_metrics(
            _make_img(4, 2, 3, orig_px),
            _make_img(4, 2, 3, cand_moved_px),
            _make_img(4, 2, 1, mask_px),
            min_mask_pixels=1,
        )
        self.assertGreater(res_moved["person_norm_residual"], 0.5)


if __name__ == "__main__":
    unittest.main()
