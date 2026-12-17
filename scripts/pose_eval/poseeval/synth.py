"""Reproducible synthetic stick-figure & geometric dataset generator (no real faces)."""

from __future__ import annotations

import json
import math
import os
import random
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

from .dataset import (
    MODES,
    SCENARIOS,
    SCHEMA_VERSION,
    VETO_FIELDS,
    DatasetSecurityError,
    is_within_git_repo,
)
from .gates import CONFIG_SCHEMA_VERSION, DEFAULT_REQUIRED_METRICS
from .png import encode_png

IMG_W = 64
IMG_H = 64
EMB_DIM = 32
SYNTH_EMBEDDING_MODEL = "synthetic-random-v0"

# Person region box: x in [16, 48), y in [6, 58)
PERSON_X0 = 16
PERSON_X1 = 48
PERSON_Y0 = 6
PERSON_Y1 = 58

_SKELETON_EDGES: Tuple[Tuple[int, int], ...] = (
    (0, 1),
    (0, 2),
    (1, 3),
    (2, 4),
    (5, 6),
    (5, 7),
    (7, 9),
    (6, 8),
    (8, 10),
    (5, 11),
    (6, 12),
    (11, 12),
    (11, 13),
    (13, 15),
    (12, 14),
    (14, 16),
)


def _ensure_safe_synth_dir(out_dir: Path) -> None:
    repo_root = is_within_git_repo(out_dir)
    if repo_root is None:
        return
    resolved_out = Path(os.path.abspath(str(out_dir))).resolve()
    allowed_roots = (
        (repo_root / "scripts" / "pose_eval" / "data").resolve(),
        (repo_root / "scripts" / "pose_eval" / "out").resolve(),
    )
    for root in allowed_roots:
        if resolved_out == root or root in resolved_out.parents:
            return
    raise DatasetSecurityError(
        f"Refusing to write synthetic dataset inside git repo ({repo_root}): {out_dir}. "
        "Use a temporary directory outside the repo or scripts/pose_eval/data/."
    )


def _base_target_pose(jitter_x: float = 0.0, jitter_y: float = 0.0) -> List[Tuple[float, float, int]]:
    pts = [
        (32.0, 14.0, 2),  # 0 nose
        (30.0, 13.0, 2),  # 1 l_eye
        (34.0, 13.0, 2),  # 2 r_eye
        (28.0, 14.0, 2),  # 3 l_ear
        (36.0, 14.0, 2),  # 4 r_ear
        (26.0, 22.0, 2),  # 5 l_shoulder
        (38.0, 22.0, 2),  # 6 r_shoulder
        (23.0, 30.0, 2),  # 7 l_elbow
        (41.0, 30.0, 2),  # 8 r_elbow
        (22.0, 37.0, 2),  # 9 l_wrist
        (42.0, 37.0, 2),  # 10 r_wrist
        (28.0, 38.0, 2),  # 11 l_hip
        (36.0, 38.0, 2),  # 12 r_hip
        (27.0, 46.0, 2),  # 13 l_knee
        (37.0, 46.0, 2),  # 14 r_knee
        (27.0, 54.0, 2),  # 15 l_ankle
        (37.0, 54.0, 2),  # 16 r_ankle
    ]
    return [(x + jitter_x, y + jitter_y, v) for x, y, v in pts]


def _shift_upper_body(
    pose: Sequence[Tuple[float, float, int]],
    dx: float,
    dy: float,
) -> List[Tuple[float, float, int]]:
    out: List[Tuple[float, float, int]] = []
    for idx, (x, y, v) in enumerate(pose):
        if idx <= 10:
            out.append((x + dx, y + dy, v))
        else:
            out.append((x, y, v))
    return out


def _draw_disk(
    buf: List[float],
    w: int,
    h: int,
    cx: float,
    cy: float,
    radius: float,
    color: Tuple[float, float, float],
) -> None:
    x0 = max(0, int(math.floor(cx - radius - 1)))
    x1 = min(w - 1, int(math.ceil(cx + radius + 1)))
    y0 = max(0, int(math.floor(cy - radius - 1)))
    y1 = min(h - 1, int(math.ceil(cy + radius + 1)))
    r2 = radius * radius
    for y in range(y0, y1 + 1):
        for x in range(x0, x1 + 1):
            if (x - cx) ** 2 + (y - cy) ** 2 <= r2:
                base = (y * w + x) * 3
                buf[base] = color[0]
                buf[base + 1] = color[1]
                buf[base + 2] = color[2]


def _draw_segment(
    buf: List[float],
    w: int,
    h: int,
    p0: Tuple[float, float],
    p1: Tuple[float, float],
    thickness: float,
    color: Tuple[float, float, float],
) -> None:
    steps = max(4, int(math.ceil(math.hypot(p1[0] - p0[0], p1[1] - p0[1]) * 2.0)))
    for s in range(steps + 1):
        t = s / float(steps)
        x = p0[0] + (p1[0] - p0[0]) * t
        y = p0[1] + (p1[1] - p0[1]) * t
        _draw_disk(buf, w, h, x, y, thickness, color)


def _render_scene(
    rng: random.Random,
    pose: Sequence[Tuple[float, float, int]],
    bg_blocks: Sequence[Tuple[float, float, float]],
    person_color: Tuple[float, float, float],
    w: int = IMG_W,
    h: int = IMG_H,
) -> Tuple[List[float], List[float]]:
    """Render geometric block background + stick figure and binary preserve_mask."""
    rgb = [0.0] * (w * h * 3)
    mask = [1.0] * (w * h)

    # 4x4 geometric block background so each synthetic item has a distinct aHash.
    for y in range(h):
        by = min(3, (y * 4) // h)
        for x in range(w):
            bx = min(3, (x * 4) // w)
            br, bg, bb = bg_blocks[by * 4 + bx]
            # Crisp geometric diagonal grid modulation
            stripe = 0.06 if ((x + y) % 8 < 4) else -0.06
            base = (y * w + x) * 3
            rgb[base] = max(0.05, min(0.95, br + stripe))
            rgb[base + 1] = max(0.05, min(0.95, bg + stripe))
            rgb[base + 2] = max(0.05, min(0.95, bb - stripe))

            if PERSON_X0 <= x < PERSON_X1 and PERSON_Y0 <= y < PERSON_Y1:
                mask[y * w + x] = 0.0
                # Textured interior inside person zone so std > 0 for color-only test
                grad = 0.12 + 0.20 * ((x - PERSON_X0) / float(PERSON_X1 - PERSON_X0))
                rgb[base] = grad
                rgb[base + 1] = grad + 0.08
                rgb[base + 2] = grad + 0.14

    # Draw stick-figure skeleton limbs & head (no real face)
    for i, j in _SKELETON_EDGES:
        x0, y0, v0 = pose[i]
        x1, y1, v1 = pose[j]
        if v0 > 0 and v1 > 0:
            _draw_segment(rgb, w, h, (x0, y0), (x1, y1), 1.3, person_color)

    # Head circle centered on nose
    nx, ny, nv = pose[0]
    if nv > 0:
        head_color = (
            min(0.85, person_color[0] + 0.12),
            min(0.85, person_color[1] + 0.12),
            min(0.85, person_color[2] + 0.05),
        )
        _draw_disk(rgb, w, h, nx, ny, 3.6, head_color)

    return rgb, mask


def _unit_vector(rng: random.Random, dim: int) -> List[float]:
    vec = [rng.gauss(0.0, 1.0) for _ in range(dim)]
    norm = math.sqrt(sum(v * v for v in vec)) or 1.0
    return [v / norm for v in vec]


def _correlated_vector(
    base: Sequence[float], rng: random.Random, noise_scale: float
) -> List[float]:
    vec = [b + rng.gauss(0.0, noise_scale) for b in base]
    norm = math.sqrt(sum(v * v for v in vec)) or 1.0
    return [v / norm for v in vec]


def _kp_to_json(pts: Sequence[Tuple[float, float, int]]) -> Dict[str, Any]:
    return {"body": [[round(x, 3), round(y, 3), int(v)] for x, y, v in pts]}


def _build_synth_config() -> Dict[str, Any]:
    """Build synthetic-only config (explicitly uncalibrated, never using 0.7)."""
    thresholds = {
        "bg_psnr_min": {"value": 35.0, "calibrated": False, "calibration_ref": None},
        "face_cosine_min": {"value": 0.80, "calibrated": False, "calibration_ref": None},
        "clothing_cosine_min": {"value": 0.80, "calibrated": False, "calibration_ref": None},
        "pose_pck_improvement_min": {"value": 0.05, "calibrated": False, "calibration_ref": None},
        "pose_oks_improvement_min": {"value": 0.02, "calibrated": False, "calibration_ref": None},
        "support_drift_max": {"value": 0.05, "calibrated": False, "calibration_ref": None},
    }
    mode_block = {
        "required_metrics": list(DEFAULT_REQUIRED_METRICS),
        "thresholds": thresholds,
        "ranking_weights": {
            "bg_psnr": 0.15,
            "face_cosine": 0.25,
            "clothing_cosine": 0.15,
            "pose_pck_improvement": 0.20,
            "pose_oks_improvement": 0.15,
            "support_drift": -0.10,
        },
        "ranking_scales": {"bg_psnr": 100.0},
    }
    return {
        "schema_version": CONFIG_SCHEMA_VERSION,
        "models": {
            "face_embedding": {
                "name": SYNTH_EMBEDDING_MODEL,
                "version": "0",
                "note": "Synthetic random vectors for pipeline verification only; NOT ArcFace.",
            },
            "clothing_embedding": {
                "name": SYNTH_EMBEDDING_MODEL,
                "version": "0",
                "note": "Synthetic random vectors for pipeline verification only.",
            },
            "pose_annotator": {"name": "synthetic-stickfigure-v0", "version": "0"},
            "vlm": {"name": "synthetic-vlm-v0", "version": "0"},
            "candidate_generators": {
                "v1": {"name": "synthetic-baseline", "version": "0.1"},
                "v2": {"name": "synthetic-candidate", "version": "0.2"},
            },
        },
        "evaluation": {
            "pck_alpha": 0.2,
            "min_mask_pixels": 16,
            "ahash_max_hamming": 4,
            "color_only": {
                "min_raw_diff": 0.03,
                "max_norm_residual": 0.15,
                "max_pose_delta": 0.01,
            },
        },
        "acceptance": {
            "min_test_items": 100,
            "max_test_items_warn": 300,
            "min_scenario_counts": {sc: 1 for sc in SCENARIOS},
        },
        "modes": {
            mode: json.loads(json.dumps(mode_block))
            for mode in MODES
        },
    }


def generate_synthetic_dataset(
    out_dir: Path,
    n: int = 24,
    seed: int = 42,
) -> Dict[str, Any]:
    """Generate a reproducible synthetic dataset covering all required edge/pass cases."""
    if n < 1:
        raise ValueError("n must be >= 1")

    target_dir = Path(out_dir)
    _ensure_safe_synth_dir(target_dir)
    rng = random.Random(seed)

    images_dir = target_dir / "images"
    masks_dir = target_dir / "masks"
    emb_dir = target_dir / "embeddings"
    images_dir.mkdir(parents=True, exist_ok=True)
    masks_dir.mkdir(parents=True, exist_ok=True)
    emb_dir.mkdir(parents=True, exist_ok=True)

    # Core 12 cases guarantee every required edge case is present when n >= 12.
    core_specs: List[Tuple[str, str, str, str, List[str]]] = [
        ("pass_calib_leak_a", "calib", "posture_correct", "sg_shared_leak", ["frontal", "standing"]),
        ("pass_dup_src", "test", "pose_optimize", "sg_0002", ["profile", "sitting"]),
        ("bg_modified", "test", "posture_correct", "sg_0003", ["geometric_background"]),
        ("color_only", "test", "smart_beauty", "sg_0004", ["striped_clothing"]),
        ("nan_embedding", "test", "posture_correct", "sg_0005", ["harsh_side_light"]),
        ("dim_mismatch", "test", "pose_optimize", "sg_0006", ["wide_angle"]),
        ("model_mismatch", "test", "smart_beauty", "sg_0007", ["multi_person"]),
        ("missing_annotation", "test", "posture_correct", "sg_0008", ["occlusion"]),
        ("size_mismatch", "test", "pose_optimize", "sg_0009", ["small_face"]),
        ("cross_split_leak_b", "test", "smart_beauty", "sg_shared_leak", ["leaning"]),
        ("duplicate_image", "test", "posture_correct", "sg_0011", ["holding_object"]),
        ("expected_skip_modified", "test", "posture_correct", "sg_0012", ["expected_skip"]),
    ]

    specs = list(core_specs[:n])
    extra_idx = 0
    while len(specs) < n:
        mode = MODES[extra_idx % len(MODES)]
        split = "calib" if (extra_idx % 4 == 0) else "test"
        sc_a = SCENARIOS[extra_idx % len(SCENARIOS)]
        sc_b = SCENARIOS[(extra_idx + 3) % (len(SCENARIOS) - 1)]  # avoid accidentally tagging everything expected_skip
        if sc_a == "expected_skip":
            kind = "expected_skip_pass"
            scs = ["expected_skip"]
        else:
            kind = "pass"
            scs = [sc_a] if sc_a == sc_b else [sc_a, sc_b]
        specs.append((kind, split, mode, f"sg_extra_{extra_idx:04d}", scs))
        extra_idx += 1

    items: List[Dict[str, Any]] = []
    saved_dup_source: Optional[Dict[str, Any]] = None

    for idx, (case_kind, split, mode, subject_group, scenarios) in enumerate(specs):
        item_id = f"synth_{idx + 1:04d}_{case_kind}"
        jx = rng.uniform(-1.5, 1.5)
        jy = rng.uniform(-1.5, 1.5)
        target_pose = _base_target_pose(jitter_x=jx, jitter_y=jy)
        orig_pose = _shift_upper_body(target_pose, dx=4.8, dy=2.4)
        v1_pose = _shift_upper_body(target_pose, dx=3.0, dy=1.5)
        v2_pose = _shift_upper_body(target_pose, dx=0.4, dy=0.2)

        bg_blocks = [
            (
                rng.uniform(0.15, 0.85),
                rng.uniform(0.15, 0.85),
                rng.uniform(0.15, 0.85),
            )
            for _ in range(16)
        ]
        person_color = (
            rng.uniform(0.45, 0.72),
            rng.uniform(0.35, 0.65),
            rng.uniform(0.40, 0.70),
        )

        orig_rgb, mask_gray = _render_scene(rng, orig_pose, bg_blocks, person_color)
        if case_kind in ("expected_skip_modified", "expected_skip_pass"):
            v1_rgb = list(orig_rgb)
            v1_pose_used = list(orig_pose)
        else:
            v1_rgb, _ = _render_scene(rng, v1_pose, bg_blocks, person_color)
            v1_pose_used = list(v1_pose)

        if case_kind == "expected_skip_pass":
            v2_rgb = list(orig_rgb)
            v2_pose_used = list(orig_pose)
        elif case_kind == "expected_skip_modified":
            v2_rgb, _ = _render_scene(rng, v2_pose, bg_blocks, person_color)
            v2_pose_used = list(v2_pose)
        elif case_kind == "color_only":
            # Keep background identical, apply affine color shift only to person region.
            v2_rgb = list(orig_rgb)
            for pidx in range(IMG_W * IMG_H):
                if mask_gray[pidx] < 0.5:
                    b = pidx * 3
                    v2_rgb[b] = min(0.95, orig_rgb[b] * 0.65 + 0.22)
                    v2_rgb[b + 1] = min(0.95, orig_rgb[b + 1] * 0.65 + 0.20)
                    v2_rgb[b + 2] = min(0.95, orig_rgb[b + 2] * 0.65 + 0.18)
            v2_pose_used = list(orig_pose)
        elif case_kind == "bg_modified":
            v2_rgb, _ = _render_scene(rng, v2_pose, bg_blocks, person_color)
            # Corrupt preserved background block in top-left corner
            for y in range(10):
                for x in range(10):
                    b = (y * IMG_W + x) * 3
                    v2_rgb[b] = 1.0 - v2_rgb[b]
                    v2_rgb[b + 1] = 1.0 - v2_rgb[b + 1]
                    v2_rgb[b + 2] = 1.0 - v2_rgb[b + 2]
            v2_pose_used = list(v2_pose)
        else:
            v2_rgb, _ = _render_scene(rng, v2_pose, bg_blocks, person_color)
            v2_pose_used = list(v2_pose)

        orig_rel = f"images/{item_id}_orig.png"
        v1_rel = f"images/{item_id}_v1.png"
        v2_rel = f"images/{item_id}_v2.png"
        mask_rel = f"masks/{item_id}_mask.png"

        if case_kind == "duplicate_image" and saved_dup_source is not None:
            # Copy exact PNG bytes of an earlier item's original image to trigger duplicate SHA-256 leakage.
            (target_dir / orig_rel).write_bytes(
                (target_dir / saved_dup_source["orig_rel"]).read_bytes()
            )
            mask_rel = saved_dup_source["mask_rel"]
            target_pose = saved_dup_source["target_pose"]
            orig_pose = saved_dup_source["orig_pose"]
            v1_pose_used = saved_dup_source["v1_pose"]
            v2_pose_used = saved_dup_source["v2_pose"]
            dup_bg = saved_dup_source["bg_blocks"]
            dup_color = (
                min(0.9, saved_dup_source["person_color"][0] + 0.03),
                saved_dup_source["person_color"][1],
                saved_dup_source["person_color"][2],
            )
            v1_rgb, _ = _render_scene(rng, v1_pose_used, dup_bg, dup_color)
            v2_rgb, _ = _render_scene(rng, v2_pose_used, dup_bg, dup_color)
        else:
            encode_png(target_dir / orig_rel, IMG_W, IMG_H, 3, orig_rgb, bit_depth=8)
            encode_png(target_dir / mask_rel, IMG_W, IMG_H, 1, mask_gray, bit_depth=8)

        encode_png(target_dir / v1_rel, IMG_W, IMG_H, 3, v1_rgb, bit_depth=8)
        if case_kind == "size_mismatch":
            # Different dimensions: 56x64
            small_rgb = [
                v2_rgb[(y * IMG_W + x) * 3 + c]
                for y in range(IMG_H)
                for x in range(56)
                for c in range(3)
            ]
            encode_png(target_dir / v2_rel, 56, IMG_H, 3, small_rgb, bit_depth=8)
        else:
            encode_png(target_dir / v2_rel, IMG_W, IMG_H, 3, v2_rgb, bit_depth=8)

        if case_kind == "pass_dup_src":
            saved_dup_source = {
                "orig_rel": orig_rel,
                "mask_rel": mask_rel,
                "target_pose": target_pose,
                "orig_pose": orig_pose,
                "v1_pose": v1_pose_used,
                "v2_pose": v2_pose_used,
                "bg_blocks": bg_blocks,
                "person_color": person_color,
            }

        # Embeddings (explicitly marked synthetic-random-v0, NOT ArcFace)
        face_orig_vec = _unit_vector(rng, EMB_DIM)
        cloth_orig_vec = _unit_vector(rng, EMB_DIM)
        face_v1_vec = _correlated_vector(face_orig_vec, rng, 0.04)
        cloth_v1_vec = _correlated_vector(cloth_orig_vec, rng, 0.04)
        face_v2_vec = _correlated_vector(face_orig_vec, rng, 0.02)
        cloth_v2_vec = _correlated_vector(cloth_orig_vec, rng, 0.02)

        face_v2_model = SYNTH_EMBEDDING_MODEL
        face_v2_dim = EMB_DIM
        cloth_v2_dim = EMB_DIM

        if case_kind == "nan_embedding":
            face_v2_vec[0] = float("nan")
        elif case_kind == "dim_mismatch":
            cloth_v2_dim = 16
            cloth_v2_vec = cloth_v2_vec[:16]
        elif case_kind == "model_mismatch":
            face_v2_model = "synthetic-other-v9"

        # Save one item's embeddings externally to exercise external JSON embedding loading
        emb_orig_entry: Any = {
            "face": {"model": SYNTH_EMBEDDING_MODEL, "dim": EMB_DIM, "vector": face_orig_vec},
            "clothing": {"model": SYNTH_EMBEDDING_MODEL, "dim": EMB_DIM, "vector": cloth_orig_vec},
        }
        if idx == 1:
            ext_rel = f"embeddings/{item_id}_orig_face.json"
            (target_dir / ext_rel).write_text(
                json.dumps(emb_orig_entry["face"], sort_keys=True),
                encoding="utf-8",
            )
            emb_orig_entry["face"] = ext_rel

        def _veto_pass(src: str) -> Dict[str, Any]:
            d: Dict[str, Any] = {"source": src}
            for vf in VETO_FIELDS:
                d[vf] = "pass"
            return d

        veto_v1 = _veto_pass("human")
        veto_v2 = _veto_pass("vlm:synthetic-vlm-v0")
        if case_kind == "missing_annotation":
            veto_v2["finger_joints"] = "unknown"

        kp_block: Dict[str, Any] = {
            "original": _kp_to_json(orig_pose),
            "target": _kp_to_json(target_pose),
            "candidates": {
                "v1": _kp_to_json(v1_pose_used),
                "v2": _kp_to_json(v2_pose_used),
            },
        }
        if case_kind == "missing_annotation":
            kp_block.pop("target")

        sp_orig = {
            "left_foot": [orig_pose[15][0], orig_pose[15][1]],
            "right_foot": [orig_pose[16][0], orig_pose[16][1]],
        }
        sp_v1 = {
            "left_foot": [v1_pose_used[15][0], v1_pose_used[15][1]],
            "right_foot": [v1_pose_used[16][0], v1_pose_used[16][1]],
        }
        sp_v2 = {
            "left_foot": [v2_pose_used[15][0], v2_pose_used[15][1]],
            "right_foot": [v2_pose_used[16][0], v2_pose_used[16][1]],
        }

        items.append(
            {
                "id": item_id,
                "subject_group": subject_group,
                "split": split,
                "mode": mode,
                "scenarios": scenarios,
                "license": {
                    "source": "synthetic-procedural-stickfigure",
                    "consent": True,
                    "license_id": "SYNTH-TEST-ONLY",
                },
                "original": orig_rel,
                "candidates": {
                    "v1": v1_rel,
                    "v2": v2_rel,
                },
                "preserve_mask": mask_rel,
                "keypoints": kp_block,
                "support_points": {
                    "original": sp_orig,
                    "candidates": {
                        "v1": sp_v1,
                        "v2": sp_v2,
                    },
                },
                "embeddings": {
                    "original": emb_orig_entry,
                    "candidates": {
                        "v1": {
                            "face": {
                                "model": SYNTH_EMBEDDING_MODEL,
                                "dim": EMB_DIM,
                                "vector": face_v1_vec,
                            },
                            "clothing": {
                                "model": SYNTH_EMBEDDING_MODEL,
                                "dim": EMB_DIM,
                                "vector": cloth_v1_vec,
                            },
                        },
                        "v2": {
                            "face": {
                                "model": face_v2_model,
                                "dim": face_v2_dim,
                                "vector": face_v2_vec,
                            },
                            "clothing": {
                                "model": SYNTH_EMBEDDING_MODEL,
                                "dim": cloth_v2_dim,
                                "vector": cloth_v2_vec,
                            },
                        },
                    },
                },
                "veto": {
                    "v1": veto_v1,
                    "v2": veto_v2,
                },
            }
        )

    manifest = {
        "schema_version": SCHEMA_VERSION,
        "synthetic": True,
        "synthetic_seed": seed,
        "synthetic_note": "Generated geometric stick-figure test data; contains no real faces or real identities.",
        "items": items,
    }
    (target_dir / "manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True, allow_nan=True) + "\n",
        encoding="utf-8",
    )

    config = _build_synth_config()
    (target_dir / "config.json").write_text(
        json.dumps(config, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )

    return {
        "out_dir": str(target_dir),
        "n": len(items),
        "seed": seed,
        "manifest": str(target_dir / "manifest.json"),
        "config": str(target_dir / "config.json"),
    }
