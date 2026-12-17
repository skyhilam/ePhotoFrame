"""Config schema, threshold calibration checks, one-vote veto gates, and ranking."""

from __future__ import annotations

import json
import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from .dataset import MODES, SCENARIOS, VETO_FIELDS, LoadedItem
from .metrics import CandidateMetrics

CONFIG_SCHEMA_VERSION = "pose_eval_config/v1"

METRIC_THRESHOLD_SPEC: Dict[str, Tuple[str, str]] = {
    "bg_psnr": ("bg_psnr_min", ">="),
    "face_cosine": ("face_cosine_min", ">="),
    "clothing_cosine": ("clothing_cosine_min", ">="),
    "pose_pck_improvement": ("pose_pck_improvement_min", ">="),
    "pose_oks_improvement": ("pose_oks_improvement_min", ">="),
    "support_drift": ("support_drift_max", "<="),
}

DEFAULT_REQUIRED_METRICS: Tuple[str, ...] = (
    "bg_psnr",
    "face_cosine",
    "clothing_cosine",
    "pose_pck_improvement",
    "pose_oks_improvement",
    "support_drift",
)


@dataclass
class ThresholdSpec:
    """Single calibrated threshold specification."""

    value: Optional[float]
    calibrated: bool
    calibration_ref: Optional[str]


@dataclass
class ModeGateConfig:
    """Per-mode required metrics, thresholds, and ranking weights."""

    mode: str
    required_metrics: List[str]
    thresholds: Dict[str, ThresholdSpec]
    ranking_weights: Dict[str, float]
    ranking_scales: Dict[str, float] = field(default_factory=lambda: {"bg_psnr": 100.0})


@dataclass
class EvalConfig:
    """Complete evaluation configuration."""

    schema_version: str
    models: Dict[str, Any]
    pck_alpha: float
    min_mask_pixels: int
    ahash_max_hamming: int
    color_only_min_raw_diff: float
    color_only_max_norm_residual: float
    color_only_max_pose_delta: float
    min_test_items: int
    max_test_items_warn: int
    min_scenario_counts: Dict[str, int]
    modes: Dict[str, ModeGateConfig]
    raw: Dict[str, Any] = field(default_factory=dict)


@dataclass
class GateDecision:
    """One-vote veto gate outcome and post-gate rank score for one (item, version)."""

    item_id: str
    version: str
    mode: Optional[str]
    passed: bool
    is_invalid: bool
    rejection_reasons: List[str]
    rank_score: Optional[float]
    metrics: Optional[CandidateMetrics]


def build_default_config() -> Dict[str, Any]:
    """Return default config template with all thresholds null and uncalibrated."""
    mode_block = {
        "required_metrics": list(DEFAULT_REQUIRED_METRICS),
        "thresholds": {
            thresh_name: {
                "value": None,
                "calibrated": False,
                "calibration_ref": None,
            }
            for thresh_name, _ in METRIC_THRESHOLD_SPEC.values()
        },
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
            "face_embedding": {"name": "unset", "version": "0"},
            "clothing_embedding": {"name": "unset", "version": "0"},
            "pose_annotator": {"name": "unset", "version": "0"},
            "vlm": {"name": "unset", "version": "0"},
            "candidate_generators": {},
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
            "min_scenario_counts": {sc: 5 for sc in SCENARIOS},
        },
        "modes": {
            mode: json.loads(json.dumps(mode_block))
            for mode in MODES
        },
    }


def _is_finite_num(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def load_config(config_path: Path) -> EvalConfig:
    """Load and validate an evaluation config JSON file."""
    path = Path(config_path)
    if not path.is_file():
        raise FileNotFoundError(f"Config file not found: {path}")
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise ValueError(f"Invalid JSON in config file {path}: {exc}") from exc

    if not isinstance(raw, dict):
        raise ValueError("Config root must be a JSON object")

    schema_version = raw.get("schema_version")
    if schema_version != CONFIG_SCHEMA_VERSION:
        raise ValueError(
            f"Unsupported config schema_version: {schema_version!r} (expected {CONFIG_SCHEMA_VERSION!r})"
        )

    models = raw.get("models")
    if not isinstance(models, dict):
        raise ValueError("Config 'models' must be an object")
    for req_model_key in ("face_embedding", "clothing_embedding", "pose_annotator", "vlm", "candidate_generators"):
        if req_model_key not in models:
            raise ValueError(f"Config 'models.{req_model_key}' is required")

    eval_cfg = raw.get("evaluation", {})
    if not isinstance(eval_cfg, dict):
        raise ValueError("Config 'evaluation' must be an object")
    pck_alpha = float(eval_cfg.get("pck_alpha", 0.2))
    min_mask_pixels = int(eval_cfg.get("min_mask_pixels", 16))
    ahash_max_hamming = int(eval_cfg.get("ahash_max_hamming", 4))
    color_cfg = eval_cfg.get("color_only", {})
    if not isinstance(color_cfg, dict):
        raise ValueError("Config 'evaluation.color_only' must be an object")
    min_raw_diff = float(color_cfg.get("min_raw_diff", 0.03))
    max_norm_residual = float(color_cfg.get("max_norm_residual", 0.15))
    max_pose_delta = float(color_cfg.get("max_pose_delta", 0.01))

    acc_cfg = raw.get("acceptance", {})
    if not isinstance(acc_cfg, dict):
        raise ValueError("Config 'acceptance' must be an object")
    min_test_items = int(acc_cfg.get("min_test_items", 100))
    max_test_items_warn = int(acc_cfg.get("max_test_items_warn", 300))
    raw_sc_counts = acc_cfg.get("min_scenario_counts", {})
    if not isinstance(raw_sc_counts, dict):
        raise ValueError("Config 'acceptance.min_scenario_counts' must be an object")
    min_scenario_counts: Dict[str, int] = {}
    for sc in SCENARIOS:
        val = raw_sc_counts.get(sc, 1)
        if not isinstance(val, int) or isinstance(val, bool) or val < 0:
            raise ValueError(f"Invalid min_scenario_counts[{sc!r}]: {val!r}")
        min_scenario_counts[sc] = val

    raw_modes = raw.get("modes")
    if not isinstance(raw_modes, dict):
        raise ValueError("Config 'modes' must be an object")

    modes: Dict[str, ModeGateConfig] = {}
    for mode_name, m_obj in raw_modes.items():
        if mode_name not in MODES:
            raise ValueError(f"Unknown mode in config: {mode_name!r}")
        if not isinstance(m_obj, dict):
            raise ValueError(f"Config for mode {mode_name!r} must be an object")

        req_metrics = m_obj.get("required_metrics")
        if not isinstance(req_metrics, list) or not req_metrics:
            raise ValueError(f"Mode {mode_name!r} must specify non-empty 'required_metrics'")
        for m in req_metrics:
            if m not in METRIC_THRESHOLD_SPEC:
                raise ValueError(f"Unknown required metric {m!r} in mode {mode_name!r}")

        # Guard against pixel-only evaluation configs.
        non_pixel_metrics = [m for m in req_metrics if m != "bg_psnr"]
        if not non_pixel_metrics:
            raise ValueError(
                f"Mode {mode_name!r} cannot rely solely on bg_psnr pixel metrics; pose/embedding metrics are required"
            )

        raw_thresh = m_obj.get("thresholds")
        if not isinstance(raw_thresh, dict):
            raise ValueError(f"Mode {mode_name!r} must specify 'thresholds' object")

        thresholds: Dict[str, ThresholdSpec] = {}
        for t_name, t_obj in raw_thresh.items():
            if not isinstance(t_obj, dict):
                raise ValueError(
                    f"Threshold {mode_name}.{t_name} must be an object {{value, calibrated, calibration_ref}}"
                )
            if "value" not in t_obj or "calibrated" not in t_obj or "calibration_ref" not in t_obj:
                raise ValueError(
                    f"Threshold {mode_name}.{t_name} must contain keys: value, calibrated, calibration_ref"
                )
            val = t_obj.get("value")
            if val is not None:
                if not _is_finite_num(val):
                    raise ValueError(f"Threshold {mode_name}.{t_name}.value must be finite number or null")
                val = float(val)
            cal = t_obj.get("calibrated")
            if not isinstance(cal, bool):
                raise ValueError(f"Threshold {mode_name}.{t_name}.calibrated must be boolean")
            cref = t_obj.get("calibration_ref")
            if cref is not None and not isinstance(cref, str):
                raise ValueError(f"Threshold {mode_name}.{t_name}.calibration_ref must be string or null")
            thresholds[t_name] = ThresholdSpec(value=val, calibrated=cal, calibration_ref=cref)

        raw_weights = m_obj.get("ranking_weights", {})
        if not isinstance(raw_weights, dict):
            raise ValueError(f"Mode {mode_name!r} 'ranking_weights' must be an object")
        weights: Dict[str, float] = {}
        for wk, wv in raw_weights.items():
            if wk not in METRIC_THRESHOLD_SPEC:
                raise ValueError(f"Unknown ranking weight metric {wk!r} in mode {mode_name!r}")
            if not _is_finite_num(wv):
                raise ValueError(f"Non-finite ranking weight for {mode_name}.{wk}")
            weights[wk] = float(wv)

        raw_scales = m_obj.get("ranking_scales", {"bg_psnr": 100.0})
        scales: Dict[str, float] = {}
        if isinstance(raw_scales, dict):
            for sk, sv in raw_scales.items():
                if _is_finite_num(sv) and sv > 0:
                    scales[sk] = float(sv)
        if "bg_psnr" not in scales:
            scales["bg_psnr"] = 100.0

        modes[mode_name] = ModeGateConfig(
            mode=mode_name,
            required_metrics=list(req_metrics),
            thresholds=thresholds,
            ranking_weights=weights,
            ranking_scales=scales,
        )

    return EvalConfig(
        schema_version=schema_version,
        models=models,
        pck_alpha=pck_alpha,
        min_mask_pixels=min_mask_pixels,
        ahash_max_hamming=ahash_max_hamming,
        color_only_min_raw_diff=min_raw_diff,
        color_only_max_norm_residual=max_norm_residual,
        color_only_max_pose_delta=max_pose_delta,
        min_test_items=min_test_items,
        max_test_items_warn=max_test_items_warn,
        min_scenario_counts=min_scenario_counts,
        modes=modes,
        raw=raw,
    )


def check_config_calibration(config: EvalConfig) -> List[str]:
    """Return reasons if any required mode or threshold is missing/null/uncalibrated."""
    issues: List[str] = []
    for mode_name in MODES:
        m_cfg = config.modes.get(mode_name)
        if m_cfg is None:
            issues.append(f"missing_mode_config:{mode_name}")
            continue
        for metric_name in m_cfg.required_metrics:
            thresh_key, _ = METRIC_THRESHOLD_SPEC[metric_name]
            spec = m_cfg.thresholds.get(thresh_key)
            if spec is None:
                issues.append(f"missing_threshold:{mode_name}.{thresh_key}")
                continue
            if spec.value is None:
                issues.append(f"threshold_null:{mode_name}.{thresh_key}")
            if not spec.calibrated:
                issues.append(f"threshold_uncalibrated:{mode_name}.{thresh_key}")
            if not spec.calibration_ref or not spec.calibration_ref.strip():
                issues.append(f"threshold_missing_calibration_ref:{mode_name}.{thresh_key}")
    return issues


def _compute_rank_score(metrics: CandidateMetrics, mode_cfg: ModeGateConfig) -> float:
    score = 0.0
    for metric_name, weight in mode_cfg.ranking_weights.items():
        mv = metrics.get_metric(metric_name)
        if mv is None or mv.value is None:
            continue
        scale = mode_cfg.ranking_scales.get(metric_name, 1.0)
        score += weight * (mv.value / scale)
    return score


def evaluate_gates(
    item: LoadedItem,
    version: str,
    metrics: Optional[CandidateMetrics],
    config: EvalConfig,
) -> GateDecision:
    """Apply hard one-vote veto gates first, then compute rank_score only if all pass."""
    reasons: List[str] = []
    is_invalid = False

    # 1. Item-level structural / schema / license / decode issues
    if item.validation.unsafe_paths:
        is_invalid = True
        reasons.append("invalid:unsafe_path")
    if item.validation.decode_errors:
        is_invalid = True
        reasons.append("invalid:image_decode")
    if item.validation.invalid_fields:
        is_invalid = True
        reasons.append("invalid:schema_fields")

    for miss in item.validation.missing_annotations:
        # Ignore missing annotations belonging strictly to a *different* candidate version.
        other_ver_specific = False
        for other_ver in item.candidate_rels:
            if other_ver != version and (
                miss.startswith(f"candidates.{other_ver}")
                or miss.startswith(f"keypoints.candidates.{other_ver}")
                or miss.startswith(f"support_points.candidates.{other_ver}")
                or miss.startswith(f"embeddings.candidates.{other_ver}")
                or miss.startswith(f"veto.{other_ver}")
            ):
                other_ver_specific = True
                break
        if not other_ver_specific:
            reasons.append(f"missing:{miss}")

    if version not in item.candidate_paths:
        reasons.append(f"missing_candidate:{version}")

    # 2. Veto fields (must all exist, have valid source, and equal 'pass')
    vrec = item.vetos.get(version)
    if vrec is None:
        if f"missing:veto.{version}" not in reasons:
            reasons.append(f"missing:veto.{version}")
    else:
        for mf in vrec.missing_fields:
            if f"missing:{mf}" not in reasons:
                reasons.append(f"missing:{mf}")
        if vrec.invalid_fields:
            is_invalid = True
        for field_name in VETO_FIELDS:
            val = vrec.values.get(field_name)
            if val == "fail":
                reasons.append(f"veto_fail:{field_name}")
            elif val == "unknown":
                reasons.append(f"veto_unknown:{field_name}")
            elif val is None and f"veto.{version}.{field_name}" not in vrec.missing_fields:
                is_invalid = True
                reasons.append(f"invalid_veto:{field_name}")

    # 3. Expected-skip gate
    is_expected_skip = "expected_skip" in item.scenarios
    expected_skip_unchanged = False
    if is_expected_skip:
        if metrics is None or metrics.image_unchanged is None:
            is_invalid = True
            reasons.append("invalid:expected_skip_unverifiable")
        elif not metrics.image_unchanged:
            reasons.append("expected_skip_modified")
        else:
            expected_skip_unchanged = True

    # 4. Color-only gate
    if metrics is not None and metrics.color_only:
        reasons.append("color_only")

    # 5. Mode & metric threshold gates
    mode_cfg = config.modes.get(item.mode) if item.mode else None
    if mode_cfg is None:
        is_invalid = True
        reasons.append(f"missing_mode_config:{item.mode}")
    elif metrics is not None:
        for metric_name in mode_cfg.required_metrics:
            mv = metrics.get_metric(metric_name)
            if mv is None or mv.status == "missing":
                reasons.append(f"missing_metric:{metric_name}")
                continue
            if mv.status == "invalid" or mv.value is None or not math.isfinite(mv.value):
                is_invalid = True
                reasons.append(f"invalid_metric:{metric_name}")
                continue

            # For properly skipped expected_skip items, do not demand positive pose improvement.
            if (
                is_expected_skip
                and expected_skip_unchanged
                and metric_name in ("pose_pck_improvement", "pose_oks_improvement")
            ):
                continue

            thresh_key, op = METRIC_THRESHOLD_SPEC[metric_name]
            spec = mode_cfg.thresholds.get(thresh_key)
            if spec is None or spec.value is None:
                reasons.append(f"threshold_unset:{thresh_key}")
                continue

            if op == ">=" and mv.value < spec.value:
                reasons.append(f"threshold_failed:{metric_name}")
            elif op == "<=" and mv.value > spec.value:
                reasons.append(f"threshold_failed:{metric_name}")

    # Deduplicate reasons preserving order
    dedup_reasons: List[str] = []
    for r in reasons:
        if r not in dedup_reasons:
            dedup_reasons.append(r)

    passed = len(dedup_reasons) == 0
    rank_score = _compute_rank_score(metrics, mode_cfg) if (passed and metrics and mode_cfg) else None

    return GateDecision(
        item_id=item.item_id,
        version=version,
        mode=item.mode,
        passed=passed,
        is_invalid=is_invalid,
        rejection_reasons=dedup_reasons,
        rank_score=rank_score,
        metrics=metrics,
    )
