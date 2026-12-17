"""Real pixel, embedding, pose, drift, and color-only metrics."""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

from .dataset import DatasetLoadResult, EmbeddingRecord, LoadedItem, PoseKeypoints
from .png import DecodedImage

PSNR_CEILING = 100.0

# Official COCO-17 per-keypoint sigmas.
COCO_SIGMAS: Tuple[float, ...] = (
    0.026,  # 0: nose
    0.025,  # 1: left_eye
    0.025,  # 2: right_eye
    0.035,  # 3: left_ear
    0.035,  # 4: right_ear
    0.079,  # 5: left_shoulder
    0.079,  # 6: right_shoulder
    0.072,  # 7: left_elbow
    0.072,  # 8: right_elbow
    0.062,  # 9: left_wrist
    0.062,  # 10: right_wrist
    0.107,  # 11: left_hip
    0.107,  # 12: right_hip
    0.087,  # 13: left_knee
    0.087,  # 14: right_knee
    0.089,  # 15: left_ankle
    0.089,  # 16: right_ankle
)


@dataclass
class MetricValue:
    """Single computed metric with status ('valid', 'invalid', or 'missing')."""

    value: Optional[float]
    status: str  # "valid" | "invalid" | "missing"
    reason: Optional[str] = None


@dataclass
class CandidateMetrics:
    """All computed metrics for one (item, candidate_version) pair."""

    item_id: str
    version: str
    bg_psnr: MetricValue
    face_cosine: MetricValue
    clothing_cosine: MetricValue
    pose_pck_orig: MetricValue
    pose_pck_cand: MetricValue
    pose_pck_improvement: MetricValue
    pose_oks_orig: MetricValue
    pose_oks_cand: MetricValue
    pose_oks_improvement: MetricValue
    support_drift: MetricValue
    support_drift_mean: Optional[float] = None
    hand_pck_improvement: Optional[float] = None
    person_raw_rmse: Optional[float] = None
    person_norm_residual: Optional[float] = None
    color_only: bool = False
    image_unchanged: Optional[bool] = None
    preserve_mask_pixels: int = 0
    person_pixels: int = 0
    notes: List[str] = field(default_factory=list)

    def get_metric(self, name: str) -> Optional[MetricValue]:
        mapping = {
            "bg_psnr": self.bg_psnr,
            "face_cosine": self.face_cosine,
            "clothing_cosine": self.clothing_cosine,
            "pose_pck_improvement": self.pose_pck_improvement,
            "pose_oks_improvement": self.pose_oks_improvement,
            "support_drift": self.support_drift,
        }
        return mapping.get(name)


def _mask_is_preserved(mask_img: DecodedImage, pixel_idx: int) -> bool:
    base = pixel_idx * mask_img.channels
    if mask_img.channels <= 2:
        return mask_img.pixels[base] >= 0.5
    r = mask_img.pixels[base]
    g = mask_img.pixels[base + 1]
    b = mask_img.pixels[base + 2]
    return ((r + g + b) / 3.0) >= 0.5


def _extract_comparable_channels(img: DecodedImage, compare_rgb: bool) -> Tuple[float, ...]:
    if not compare_rgb:
        if img.channels == 1:
            return img.pixels
        stride = img.channels
        return tuple(img.pixels[i] for i in range(0, len(img.pixels), stride))

    if img.channels == 3:
        return img.pixels

    out: List[float] = []
    px = img.pixels
    n = img.width * img.height
    if img.channels == 4:
        for idx in range(n):
            b = idx * 4
            out.extend((px[b], px[b + 1], px[b + 2]))
    elif img.channels == 1:
        for v in px:
            out.extend((v, v, v))
    else:
        for idx in range(n):
            v = px[idx * 2]
            out.extend((v, v, v))
    return tuple(out)


def compute_image_region_metrics(
    orig_img: Optional[DecodedImage],
    cand_img: Optional[DecodedImage],
    mask_img: Optional[DecodedImage],
    min_mask_pixels: int = 1,
    orig_error: Optional[str] = None,
    cand_error: Optional[str] = None,
    mask_error: Optional[str] = None,
) -> Dict[str, Any]:
    """Compute bg_psnr on preserve_mask and raw/normalized differences on person region."""
    if orig_img is None or cand_img is None or mask_img is None:
        reasons = [r for r in (orig_error, cand_error, mask_error) if r]
        detail = "; ".join(reasons) if reasons else "missing or undecodable image/mask"
        return {
            "bg_psnr": MetricValue(None, "invalid", detail),
            "person_raw_rmse": None,
            "person_norm_residual": None,
            "preserve_mask_pixels": 0,
            "person_pixels": 0,
            "max_abs_diff": None,
        }

    if (orig_img.width, orig_img.height) != (cand_img.width, cand_img.height):
        return {
            "bg_psnr": MetricValue(
                None,
                "invalid",
                f"image dimension mismatch: original {orig_img.width}x{orig_img.height} vs candidate {cand_img.width}x{cand_img.height}",
            ),
            "person_raw_rmse": None,
            "person_norm_residual": None,
            "preserve_mask_pixels": 0,
            "person_pixels": 0,
            "max_abs_diff": None,
        }

    if (orig_img.width, orig_img.height) != (mask_img.width, mask_img.height):
        return {
            "bg_psnr": MetricValue(
                None,
                "invalid",
                f"mask dimension mismatch: image {orig_img.width}x{orig_img.height} vs mask {mask_img.width}x{mask_img.height}",
            ),
            "person_raw_rmse": None,
            "person_norm_residual": None,
            "preserve_mask_pixels": 0,
            "person_pixels": 0,
            "max_abs_diff": None,
        }

    compare_rgb = not (orig_img.channels <= 2 and cand_img.channels <= 2)
    ch = 3 if compare_rgb else 1
    orig_vals = _extract_comparable_channels(orig_img, compare_rgb=compare_rgb)
    cand_vals = _extract_comparable_channels(cand_img, compare_rgb=compare_rgb)

    total_pixels = orig_img.width * orig_img.height
    bg_sq_sum = 0.0
    bg_count = 0

    person_sq_sum = 0.0
    person_count = 0
    person_orig_ch: List[List[float]] = [[] for _ in range(ch)]
    person_cand_ch: List[List[float]] = [[] for _ in range(ch)]
    max_abs_diff = 0.0

    for idx in range(total_pixels):
        base = idx * ch
        in_bg = _mask_is_preserved(mask_img, idx)
        if in_bg:
            bg_count += 1
            for c in range(ch):
                diff = orig_vals[base + c] - cand_vals[base + c]
                adiff = abs(diff)
                if adiff > max_abs_diff:
                    max_abs_diff = adiff
                bg_sq_sum += diff * diff
        else:
            person_count += 1
            for c in range(ch):
                ov = orig_vals[base + c]
                cv = cand_vals[base + c]
                diff = ov - cv
                adiff = abs(diff)
                if adiff > max_abs_diff:
                    max_abs_diff = adiff
                person_sq_sum += diff * diff
                person_orig_ch[c].append(ov)
                person_cand_ch[c].append(cv)

    required_min = max(1, int(min_mask_pixels))
    if bg_count < required_min:
        bg_metric = MetricValue(
            None,
            "invalid",
            f"preserve_mask pixel count {bg_count} below minimum {required_min}",
        )
    else:
        mse = bg_sq_sum / (bg_count * ch)
        if mse == 0.0:
            psnr_val = PSNR_CEILING
        else:
            psnr_val = min(PSNR_CEILING, 10.0 * math.log10(1.0 / mse))
        bg_metric = MetricValue(psnr_val, "valid")

    person_raw_rmse: Optional[float] = None
    person_norm_residual: Optional[float] = None
    if person_count > 0:
        person_raw_rmse = math.sqrt(person_sq_sum / (person_count * ch))
        ch_residuals: List[float] = []
        for c in range(ch):
            xs = person_orig_ch[c]
            ys = person_cand_ch[c]
            n = float(person_count)
            mu_x = sum(xs) / n
            mu_y = sum(ys) / n
            var_x = sum((v - mu_x) ** 2 for v in xs) / n
            var_y = sum((v - mu_y) ** 2 for v in ys) / n
            std_x = math.sqrt(var_x)
            std_y = math.sqrt(var_y)
            if std_x <= 1e-8 and std_y <= 1e-8:
                ch_residuals.append(0.0)
            elif std_x <= 1e-8 or std_y <= 1e-8:
                ch_residuals.append(1.0)
            else:
                res_sq = sum(
                    (((vx - mu_x) / std_x) - ((vy - mu_y) / std_y)) ** 2
                    for vx, vy in zip(xs, ys)
                )
                ch_residuals.append(math.sqrt(res_sq / n))
        person_norm_residual = sum(ch_residuals) / ch

    return {
        "bg_psnr": bg_metric,
        "person_raw_rmse": person_raw_rmse,
        "person_norm_residual": person_norm_residual,
        "preserve_mask_pixels": bg_count,
        "person_pixels": person_count,
        "max_abs_diff": max_abs_diff,
    }


def compute_bg_psnr(
    orig_img: Optional[DecodedImage],
    cand_img: Optional[DecodedImage],
    mask_img: Optional[DecodedImage],
    min_mask_pixels: int = 1,
) -> MetricValue:
    """Compute PSNR strictly inside preserve_mask."""
    res = compute_image_region_metrics(
        orig_img=orig_img,
        cand_img=cand_img,
        mask_img=mask_img,
        min_mask_pixels=min_mask_pixels,
    )
    return res["bg_psnr"]


def _validate_vector(rec: EmbeddingRecord, label: str) -> Tuple[Optional[List[float]], Optional[str], bool]:
    if rec.missing:
        return None, f"{label}: missing", True
    if rec.error:
        return None, rec.error, False
    if not rec.model or rec.dim is None or rec.dim <= 0 or rec.vector is None:
        return None, f"{label}: incomplete embedding metadata", False
    if len(rec.vector) != rec.dim:
        return None, f"{label}: vector length {len(rec.vector)} != declared dim {rec.dim}", False
    cleaned: List[float] = []
    for idx, val in enumerate(rec.vector):
        if not isinstance(val, (int, float)) or isinstance(val, bool) or not math.isfinite(val):
            return None, f"{label}: non-finite value at index {idx}", False
        cleaned.append(float(val))
    return cleaned, None, False


def compute_embedding_cosine(
    orig: Optional[EmbeddingRecord],
    cand: Optional[EmbeddingRecord],
    kind: str,
) -> MetricValue:
    """Compute cosine similarity requiring identical model, identical dim, finite values, non-zero norms."""
    if orig is None or cand is None:
        return MetricValue(None, "missing", f"{kind} embedding missing")
    if orig.missing or cand.missing:
        return MetricValue(None, "missing", f"{kind} embedding missing")

    vec_a, err_a, miss_a = _validate_vector(orig, f"original.{kind}")
    if err_a:
        return MetricValue(None, "missing" if miss_a else "invalid", err_a)
    vec_b, err_b, miss_b = _validate_vector(cand, f"candidate.{kind}")
    if err_b:
        return MetricValue(None, "missing" if miss_b else "invalid", err_b)

    assert vec_a is not None and vec_b is not None
    if orig.model != cand.model:
        return MetricValue(
            None,
            "invalid",
            f"{kind} model mismatch: {orig.model!r} != {cand.model!r}",
        )
    if orig.dim != cand.dim:
        return MetricValue(
            None,
            "invalid",
            f"{kind} dim mismatch: {orig.dim} != {cand.dim}",
        )

    norm_a = math.sqrt(sum(a * a for a in vec_a))
    norm_b = math.sqrt(sum(b * b for b in vec_b))
    if norm_a == 0.0 or norm_b == 0.0 or not math.isfinite(norm_a) or not math.isfinite(norm_b):
        return MetricValue(None, "invalid", f"{kind} zero or non-finite vector norm")

    dot = sum(a * b for a, b in zip(vec_a, vec_b))
    cos = dot / (norm_a * norm_b)
    if not math.isfinite(cos):
        return MetricValue(None, "invalid", f"{kind} cosine is non-finite")
    return MetricValue(max(-1.0, min(1.0, cos)), "valid")


def _compute_torso_scale(target_body: Sequence[Tuple[float, float, int]]) -> Optional[float]:
    shoulders = [(target_body[i][0], target_body[i][1]) for i in (5, 6) if target_body[i][2] > 0]
    hips = [(target_body[i][0], target_body[i][1]) for i in (11, 12) if target_body[i][2] > 0]
    if not shoulders or not hips:
        return None
    sx = sum(p[0] for p in shoulders) / len(shoulders)
    sy = sum(p[1] for p in shoulders) / len(shoulders)
    hx = sum(p[0] for p in hips) / len(hips)
    hy = sum(p[1] for p in hips) / len(hips)
    scale = math.hypot(sx - hx, sy - hy)
    return scale if scale > 1e-6 else None


def _compute_oks_area(
    target_body: Sequence[Tuple[float, float, int]],
    person_area: Optional[float] = None,
    person_bbox: Optional[Tuple[float, float, float, float]] = None,
) -> Optional[float]:
    if person_area is not None and person_area > 0:
        return float(person_area)
    if person_bbox is not None and person_bbox[2] > 0 and person_bbox[3] > 0:
        return float(person_bbox[2] * person_bbox[3])

    vis = [(x, y) for x, y, v in target_body if v > 0]
    if len(vis) < 2:
        return None
    xs = [p[0] for p in vis]
    ys = [p[1] for p in vis]
    kp_w = max(xs) - min(xs)
    kp_h = max(ys) - min(ys)
    w = max(kp_w, 0.3 * kp_h)
    h = max(kp_h, 0.3 * kp_w)
    area = w * h
    return area if area > 1e-6 else None


def compute_pck(
    pred_body: Sequence[Tuple[float, float, int]],
    target_body: Sequence[Tuple[float, float, int]],
    alpha: float = 0.2,
    torso_scale: Optional[float] = None,
) -> MetricValue:
    """Compute torso-normalized PCK@alpha over visible target COCO-17 keypoints."""
    if len(pred_body) != 17 or len(target_body) != 17:
        return MetricValue(None, "invalid", "COCO-17 body keypoints must have length 17")
    if alpha <= 0 or not math.isfinite(alpha):
        return MetricValue(None, "invalid", f"invalid pck_alpha: {alpha}")

    scale = torso_scale if torso_scale is not None else _compute_torso_scale(target_body)
    if scale is None or scale <= 1e-6:
        return MetricValue(None, "invalid", "cannot compute positive torso scale from target keypoints")

    thresh = alpha * scale
    visible_total = 0
    correct = 0
    for idx in range(17):
        tx, ty, tv = target_body[idx]
        if tv <= 0:
            continue
        visible_total += 1
        px, py, pv = pred_body[idx]
        if pv > 0 and math.hypot(px - tx, py - ty) <= thresh:
            correct += 1

    if visible_total == 0:
        return MetricValue(None, "invalid", "no visible target keypoints")
    return MetricValue(correct / float(visible_total), "valid")


def compute_oks(
    pred_body: Sequence[Tuple[float, float, int]],
    target_body: Sequence[Tuple[float, float, int]],
    person_area: Optional[float] = None,
    person_bbox: Optional[Tuple[float, float, float, float]] = None,
) -> MetricValue:
    """Compute COCO Object Keypoint Similarity (OKS) over visible target COCO-17 keypoints."""
    if len(pred_body) != 17 or len(target_body) != 17:
        return MetricValue(None, "invalid", "COCO-17 body keypoints must have length 17")

    area = _compute_oks_area(target_body, person_area=person_area, person_bbox=person_bbox)
    if area is None or area <= 1e-6:
        return MetricValue(None, "invalid", "cannot compute positive person area for OKS")

    visible_total = 0
    score_sum = 0.0
    for idx in range(17):
        tx, ty, tv = target_body[idx]
        if tv <= 0:
            continue
        visible_total += 1
        px, py, pv = pred_body[idx]
        if pv <= 0:
            continue
        d_sq = (px - tx) ** 2 + (py - ty) ** 2
        var = (2.0 * COCO_SIGMAS[idx]) ** 2
        score_sum += math.exp(-d_sq / (2.0 * area * var))

    if visible_total == 0:
        return MetricValue(None, "invalid", "no visible target keypoints")
    return MetricValue(score_sum / float(visible_total), "valid")


def _compute_hand_pck(
    pred_hand: Optional[Sequence[Tuple[float, float, int]]],
    target_hand: Optional[Sequence[Tuple[float, float, int]]],
    torso_scale: Optional[float],
    alpha: float,
) -> Optional[float]:
    if not pred_hand or not target_hand or len(pred_hand) != 21 or len(target_hand) != 21:
        return None
    vis = [(x, y) for x, y, v in target_hand if v > 0]
    if len(vis) < 2:
        return None
    hand_span = max(
        max(p[0] for p in vis) - min(p[0] for p in vis),
        max(p[1] for p in vis) - min(p[1] for p in vis),
    )
    scale = hand_span if hand_span > 1e-6 else torso_scale
    if scale is None or scale <= 1e-6:
        return None
    thresh = alpha * scale
    total = 0
    ok = 0
    for (px, py, pv), (tx, ty, tv) in zip(pred_hand, target_hand):
        if tv <= 0:
            continue
        total += 1
        if pv > 0 and math.hypot(px - tx, py - ty) <= thresh:
            ok += 1
    return (ok / float(total)) if total > 0 else None


def compute_person_height(
    keypoints_orig: Optional[PoseKeypoints],
    person_height: Optional[float] = None,
    person_bbox: Optional[Tuple[float, float, float, float]] = None,
) -> Optional[float]:
    """Compute person height in pixels for normalizing support drift."""
    if person_height is not None and person_height > 0:
        return float(person_height)
    if person_bbox is not None and person_bbox[3] > 0:
        return float(person_bbox[3])
    if keypoints_orig is None or keypoints_orig.body is None:
        return None
    ys = [y for _, y, v in keypoints_orig.body if v > 0]
    if len(ys) < 2:
        return None
    span = max(ys) - min(ys)
    return span if span > 1e-6 else None


def compute_support_drift(
    support_orig: Optional[Dict[str, Tuple[float, float, int]]],
    support_cand: Optional[Dict[str, Tuple[float, float, int]]],
    person_height: Optional[float],
) -> Tuple[MetricValue, Optional[float]]:
    """Compute max and mean support point drift normalized by person height."""
    if support_orig is None or support_cand is None:
        return MetricValue(None, "missing", "support_points missing"), None
    if person_height is None or person_height <= 1e-6:
        return MetricValue(None, "invalid", "cannot determine positive person height"), None

    dists: List[float] = []
    for key, (ox, oy, ov) in support_orig.items():
        if ov <= 0 or key not in support_cand:
            continue
        cx, cy, cv = support_cand[key]
        if cv <= 0:
            continue
        dists.append(math.hypot(cx - ox, cy - oy))

    if not dists:
        return MetricValue(None, "invalid", "no matching visible support points"), None

    max_drift = max(dists) / person_height
    mean_drift = (sum(dists) / len(dists)) / person_height
    return MetricValue(max_drift, "valid"), mean_drift


def evaluate_candidate_metrics(
    item: LoadedItem,
    version: str,
    dataset: DatasetLoadResult,
    pck_alpha: float = 0.2,
    min_mask_pixels: int = 16,
    color_only_min_raw_diff: float = 0.03,
    color_only_max_norm_residual: float = 0.15,
    color_only_max_pose_delta: float = 0.01,
) -> CandidateMetrics:
    """Compute all metrics for one item and candidate version."""
    orig_path = item.original_path
    cand_path = item.candidate_paths.get(version)
    mask_path = item.preserve_mask_path

    orig_img = dataset.decoded_images.get(orig_path) if orig_path else None
    cand_img = dataset.decoded_images.get(cand_path) if cand_path else None
    mask_img = dataset.decoded_images.get(mask_path) if mask_path else None

    orig_err = dataset.decode_failures.get(orig_path) if orig_path else "original image missing"
    cand_err = dataset.decode_failures.get(cand_path) if cand_path else f"candidate {version} image missing"
    mask_err = dataset.decode_failures.get(mask_path) if mask_path else "preserve_mask missing"

    img_res = compute_image_region_metrics(
        orig_img=orig_img,
        cand_img=cand_img,
        mask_img=mask_img,
        min_mask_pixels=min_mask_pixels,
        orig_error=orig_err,
        cand_error=cand_err,
        mask_error=mask_err,
    )

    image_unchanged: Optional[bool] = None
    if orig_path and cand_path:
        orig_sha = dataset.image_sha256.get(orig_path)
        cand_sha = dataset.image_sha256.get(cand_path)
        if orig_sha and cand_sha and orig_sha == cand_sha:
            image_unchanged = True
        elif img_res["max_abs_diff"] is not None:
            image_unchanged = img_res["max_abs_diff"] <= 1e-6

    # Embeddings
    orig_embs = item.embeddings_orig
    cand_embs = item.embeddings_candidates.get(version, {})
    face_cos = compute_embedding_cosine(orig_embs.get("face"), cand_embs.get("face"), "face")
    cloth_cos = compute_embedding_cosine(orig_embs.get("clothing"), cand_embs.get("clothing"), "clothing")

    # Pose PCK & OKS
    kp_orig = item.keypoints_orig
    kp_tgt = item.keypoints_target
    kp_cand = item.keypoints_candidates.get(version)

    if kp_tgt is None or kp_tgt.body is None:
        reason = kp_tgt.error if kp_tgt and kp_tgt.error else "keypoints.target missing"
        status = "invalid" if (kp_tgt and kp_tgt.error) else "missing"
        pck_orig = MetricValue(None, status, reason)
        pck_cand = MetricValue(None, status, reason)
        pck_imp = MetricValue(None, status, reason)
        oks_orig = MetricValue(None, status, reason)
        oks_cand = MetricValue(None, status, reason)
        oks_imp = MetricValue(None, status, reason)
    else:
        torso_scale = _compute_torso_scale(kp_tgt.body)
        if kp_orig is None or kp_orig.body is None:
            r_o = kp_orig.error if kp_orig and kp_orig.error else "keypoints.original missing"
            s_o = "invalid" if (kp_orig and kp_orig.error) else "missing"
            pck_orig = MetricValue(None, s_o, r_o)
            oks_orig = MetricValue(None, s_o, r_o)
        else:
            pck_orig = compute_pck(kp_orig.body, kp_tgt.body, alpha=pck_alpha, torso_scale=torso_scale)
            oks_orig = compute_oks(
                kp_orig.body, kp_tgt.body, person_area=item.person_area, person_bbox=item.person_bbox
            )

        if kp_cand is None or kp_cand.body is None:
            r_c = kp_cand.error if kp_cand and kp_cand.error else f"keypoints.candidates.{version} missing"
            s_c = "invalid" if (kp_cand and kp_cand.error) else "missing"
            pck_cand = MetricValue(None, s_c, r_c)
            oks_cand = MetricValue(None, s_c, r_c)
        else:
            pck_cand = compute_pck(kp_cand.body, kp_tgt.body, alpha=pck_alpha, torso_scale=torso_scale)
            oks_cand = compute_oks(
                kp_cand.body, kp_tgt.body, person_area=item.person_area, person_bbox=item.person_bbox
            )

        if pck_orig.status == "valid" and pck_cand.status == "valid":
            assert pck_orig.value is not None and pck_cand.value is not None
            pck_imp = MetricValue(pck_cand.value - pck_orig.value, "valid")
        else:
            bad = pck_cand if pck_cand.status != "valid" else pck_orig
            pck_imp = MetricValue(None, bad.status, bad.reason)

        if oks_orig.status == "valid" and oks_cand.status == "valid":
            assert oks_orig.value is not None and oks_cand.value is not None
            oks_imp = MetricValue(oks_cand.value - oks_orig.value, "valid")
        else:
            bad = oks_cand if oks_cand.status != "valid" else oks_orig
            oks_imp = MetricValue(None, bad.status, bad.reason)

    # Optional 21-point hand PCK improvement
    hand_imp: Optional[float] = None
    if kp_tgt and kp_orig and kp_cand:
        torso_scale = _compute_torso_scale(kp_tgt.body) if kp_tgt.body else None
        hand_deltas: List[float] = []
        for side in ("left_hand", "right_hand"):
            th = getattr(kp_tgt, side)
            oh = getattr(kp_orig, side)
            ch_pts = getattr(kp_cand, side)
            op = _compute_hand_pck(oh, th, torso_scale, pck_alpha)
            cp = _compute_hand_pck(ch_pts, th, torso_scale, pck_alpha)
            if op is not None and cp is not None:
                hand_deltas.append(cp - op)
        if hand_deltas:
            hand_imp = sum(hand_deltas) / len(hand_deltas)

    # Support drift
    p_height = compute_person_height(
        kp_orig, person_height=item.person_height, person_bbox=item.person_bbox
    )
    support_drift, support_drift_mean = compute_support_drift(
        item.support_orig, item.support_candidates.get(version), p_height
    )

    # Color-only detection
    person_raw_rmse = img_res["person_raw_rmse"]
    person_norm_residual = img_res["person_norm_residual"]
    color_only = False
    if (
        person_raw_rmse is not None
        and person_norm_residual is not None
        and pck_imp.status == "valid"
        and oks_imp.status == "valid"
        and pck_imp.value is not None
        and oks_imp.value is not None
    ):
        if (
            person_raw_rmse >= color_only_min_raw_diff
            and person_norm_residual <= color_only_max_norm_residual
            and abs(pck_imp.value) <= color_only_max_pose_delta
            and abs(oks_imp.value) <= color_only_max_pose_delta
        ):
            color_only = True

    return CandidateMetrics(
        item_id=item.item_id,
        version=version,
        bg_psnr=img_res["bg_psnr"],
        face_cosine=face_cos,
        clothing_cosine=cloth_cos,
        pose_pck_orig=pck_orig,
        pose_pck_cand=pck_cand,
        pose_pck_improvement=pck_imp,
        pose_oks_orig=oks_orig,
        pose_oks_cand=oks_cand,
        pose_oks_improvement=oks_imp,
        support_drift=support_drift,
        support_drift_mean=support_drift_mean,
        hand_pck_improvement=hand_imp,
        person_raw_rmse=person_raw_rmse,
        person_norm_residual=person_norm_residual,
        color_only=color_only,
        image_unchanged=image_unchanged,
        preserve_mask_pixels=img_res["preserve_mask_pixels"],
        person_pixels=img_res["person_pixels"],
    )
