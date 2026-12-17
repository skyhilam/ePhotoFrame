"""Validation, baseline-vs-candidate comparison, and JSON/Markdown reporting."""

from __future__ import annotations

import json
import math
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

from .dataset import (
    MODES,
    SCENARIOS,
    SYNTHETIC_EMBEDDING_MODELS,
    DatasetLoadResult,
    LoadedItem,
    ensure_safe_output_dir,
    load_dataset,
)
from .gates import (
    EvalConfig,
    GateDecision,
    check_config_calibration,
    evaluate_gates,
)
from .metrics import CandidateMetrics, evaluate_candidate_metrics
from .png import DEFAULT_SIPS_BIN

EXIT_ACCEPTED = 0
EXIT_ERROR = 1
EXIT_NOT_ACCEPTED = 3

METRIC_KEYS: Tuple[str, ...] = (
    "bg_psnr",
    "face_cosine",
    "clothing_cosine",
    "pose_pck_improvement",
    "pose_oks_improvement",
    "support_drift",
)


def _percentile(values: Sequence[float], q: float) -> Optional[float]:
    if not values:
        return None
    s = sorted(values)
    if len(s) == 1:
        return float(s[0])
    idx = q * (len(s) - 1)
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return float(s[lo])
    frac = idx - lo
    return float(s[lo] * (1.0 - frac) + s[hi] * frac)


def _sanitize_json(obj: Any) -> Any:
    if isinstance(obj, float):
        return obj if math.isfinite(obj) else None
    if isinstance(obj, dict):
        return {str(k): _sanitize_json(v) for k, v in obj.items()}
    if isinstance(obj, (list, tuple)):
        return [_sanitize_json(v) for v in obj]
    return obj


def _write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    cleaned = _sanitize_json(data)
    path.write_text(
        json.dumps(cleaned, indent=2, ensure_ascii=False, allow_nan=False) + "\n",
        encoding="utf-8",
    )


def compute_scenario_coverage(
    items: Sequence[LoadedItem],
    min_scenario_counts: Dict[str, int],
) -> Dict[str, Any]:
    """Compute calib/test/total counts for all controlled scenarios."""
    calib_counts: Dict[str, int] = {sc: 0 for sc in SCENARIOS}
    test_counts: Dict[str, int] = {sc: 0 for sc in SCENARIOS}
    total_counts: Dict[str, int] = {sc: 0 for sc in SCENARIOS}

    for item in items:
        for sc in item.scenarios:
            if sc not in total_counts:
                continue
            total_counts[sc] += 1
            if item.split == "calib":
                calib_counts[sc] += 1
            elif item.split == "test":
                test_counts[sc] += 1

    rows: List[Dict[str, Any]] = []
    missing_scenarios: List[str] = []
    insufficient_scenarios: List[str] = []
    for sc in SCENARIOS:
        req = int(min_scenario_counts.get(sc, 1))
        tc = test_counts[sc]
        if tc == 0 and req > 0:
            status = "missing"
            missing_scenarios.append(sc)
        elif tc < req:
            status = "insufficient"
            insufficient_scenarios.append(sc)
        else:
            status = "ok"
        rows.append(
            {
                "scenario": sc,
                "calib_count": calib_counts[sc],
                "test_count": tc,
                "total_count": total_counts[sc],
                "required_min_test": req,
                "status": status,
            }
        )

    return {
        "rows": rows,
        "missing_scenarios": missing_scenarios,
        "insufficient_scenarios": insufficient_scenarios,
    }


def _collect_acceptance_status(
    dataset: DatasetLoadResult,
    config: Optional[EvalConfig],
    coverage: Dict[str, Any],
    extra_invalid_reasons: Optional[List[str]] = None,
) -> Tuple[str, List[str], List[str]]:
    reasons: List[str] = []
    warnings: List[str] = list(dataset.warnings)

    if dataset.synthetic:
        reasons.append("synthetic_dataset_not_for_real_acceptance")
    if dataset.synthetic_embedding_refs:
        synth_item_ids = {
            ref.get("item_id")
            for ref in dataset.synthetic_embedding_refs
            if isinstance(ref, dict) and ref.get("item_id") is not None
        }
        item_count = len(synth_item_ids) if synth_item_ids else len(dataset.synthetic_embedding_refs)
        reasons.append(f"synthetic_embedding_model_in_dataset:{item_count}_items")
    if config is not None and isinstance(config.models, dict):
        for model_key in ("face_embedding", "clothing_embedding"):
            model_cfg = config.models.get(model_key)
            if not isinstance(model_cfg, dict):
                continue
            model_name = model_cfg.get("name")
            if isinstance(model_name, str) and model_name.strip().lower() in SYNTHETIC_EMBEDDING_MODELS:
                reasons.append(f"synthetic_embedding_model_in_config:{model_key}")

    test_count = sum(1 for item in dataset.items if item.split == "test")
    min_test = config.min_test_items if config else 100
    max_test_warn = config.max_test_items_warn if config else 300

    if test_count < min_test:
        reasons.append(f"insufficient_test_items:{test_count}<{min_test}")
    if test_count > max_test_warn:
        warnings.append(
            f"test_items_exceed_recommended_range:{test_count}>{max_test_warn}"
        )

    if dataset.global_errors:
        reasons.extend(dataset.global_errors)
    if dataset.unsafe_paths:
        reasons.append(f"unsafe_paths:{len(dataset.unsafe_paths)}")
    if dataset.has_missing_annotations:
        missing_count = sum(1 for it in dataset.items if it.validation.missing_annotations)
        reasons.append(f"missing_annotations:{missing_count}_items")
    if dataset.has_invalid_items:
        invalid_count = sum(
            1
            for it in dataset.items
            if it.validation.invalid_fields or it.validation.decode_errors
        )
        reasons.append(f"invalid_items:{invalid_count}_items")
    if extra_invalid_reasons:
        for r in extra_invalid_reasons:
            if r not in reasons:
                reasons.append(r)

    if dataset.cross_split_leakage:
        reasons.append(
            f"cross_split_subject_group_leakage:{len(dataset.cross_split_leakage)}"
        )
    if dataset.duplicate_sha256_leakage:
        reasons.append(
            f"duplicate_sha256_leakage:{len(dataset.duplicate_sha256_leakage)}"
        )

    if config is None:
        reasons.append("config_not_provided_cannot_verify_calibrated_thresholds")
    else:
        cal_issues = check_config_calibration(config)
        if cal_issues:
            reasons.extend(cal_issues)

    if coverage["missing_scenarios"]:
        reasons.append(
            f"missing_scenarios:{','.join(coverage['missing_scenarios'])}"
        )
    if coverage["insufficient_scenarios"]:
        reasons.append(
            f"insufficient_scenarios:{','.join(coverage['insufficient_scenarios'])}"
        )

    status = "ACCEPTED" if not reasons else "NOT_ACCEPTED"
    return status, reasons, warnings


def _render_validate_md(report: Dict[str, Any]) -> str:
    status = report["status"]
    banner = (
        "ACCEPTED"
        if status == "ACCEPTED"
        else "未驗收 NOT_ACCEPTED"
    )
    lines: List[str] = [
        f"# ePhotoFrame 修姿資料集驗證報告 — {banner}",
        "",
    ]
    if report.get("synthetic"):
        lines.extend(
            [
                "> **注意：本報告資料來源為合成資料（SYNTHETIC DATA），僅用於流程與指標驗證，不可作為真實圖片驗收依據。**",
                "",
            ]
        )

    lines.extend(
        [
            f"- **驗收狀態**: `{banner}`",
            f"- **資料集項目數**: total={report['counts']['total']}, calib={report['counts']['calib']}, test={report['counts']['test']}",
            f"- **是否合成資料**: `{report['synthetic']}`",
            "",
        ]
    )

    if report["not_accepted_reasons"]:
        lines.append("## 未驗收原因")
        for r in report["not_accepted_reasons"]:
            lines.append(f"- `{r}`")
        lines.append("")

    if report["warnings"]:
        lines.append("## 警告")
        for w in report["warnings"]:
            lines.append(f"- {w}")
        lines.append("")

    lines.append("## 資料洩漏與重複檢查")
    lines.append(
        f"- 跨 split 同 subject_group 洩漏: `{len(report['leakage']['cross_split_subject_group'])}`"
    )
    lines.append(
        f"- 跨項目同 SHA-256 重複: `{len(report['leakage']['duplicate_sha256'])}`"
    )
    lines.append(
        f"- 8x8 aHash 近重複警告: `{len(report['ahash_near_duplicates'])}`"
    )
    lines.append("")

    lines.append("## 情境覆蓋表")
    lines.append("| 情境 | calib | test | total | 最少需求 (test) | 狀態 |")
    lines.append("| --- | ---: | ---: | ---: | ---: | --- |")
    for row in report["scenario_coverage"]["rows"]:
        lines.append(
            f"| {row['scenario']} | {row['calib_count']} | {row['test_count']} | "
            f"{row['total_count']} | {row['required_min_test']} | {row['status']} |"
        )
    lines.append("")

    if report["missing_annotations_by_item"]:
        lines.append("## 缺失標註明細（逐欄）")
        for item_id, fields in sorted(report["missing_annotations_by_item"].items()):
            lines.append(f"- `{item_id}`: {', '.join(fields)}")
        lines.append("")

    return "\n".join(lines) + "\n"


def run_validate(
    dataset_dir: Path,
    config_path: Optional[Path] = None,
    out_dir: Optional[Path] = None,
    allow_synthetic: bool = False,
    sips_bin: str = DEFAULT_SIPS_BIN,
) -> Tuple[Dict[str, Any], int]:
    """Validate dataset integrity, annotations, leakage, coverage, and optional config."""
    if out_dir is not None:
        ensure_safe_output_dir(out_dir)

    config: Optional[EvalConfig] = None
    if config_path is not None:
        from .gates import load_config

        config = load_config(config_path)

    ahash_max = config.ahash_max_hamming if config else 4
    dataset = load_dataset(
        dataset_dir=dataset_dir,
        allow_synthetic=allow_synthetic,
        sips_bin=sips_bin,
        ahash_max_hamming=ahash_max,
        decode_images=True,
    )

    min_sc = (
        config.min_scenario_counts
        if config
        else {sc: 1 for sc in SCENARIOS}
    )
    coverage = compute_scenario_coverage(dataset.items, min_sc)

    # Check embedding / image dimension / metric level invalids across all present versions
    extra_invalid_items: Dict[str, List[str]] = {}
    for item in dataset.items:
        for ver in sorted(item.candidate_paths.keys()):
            m = evaluate_candidate_metrics(
                item=item,
                version=ver,
                dataset=dataset,
                pck_alpha=config.pck_alpha if config else 0.2,
                min_mask_pixels=config.min_mask_pixels if config else 16,
            )
            for mk in METRIC_KEYS:
                mv = m.get_metric(mk)
                if mv is not None and mv.status == "invalid":
                    extra_invalid_items.setdefault(item.item_id, []).append(
                        f"{ver}.{mk}: {mv.reason}"
                    )

    extra_reasons: List[str] = []
    if extra_invalid_items:
        extra_reasons.append(f"invalid_metric_inputs:{len(extra_invalid_items)}_items")

    status, reasons, warnings = _collect_acceptance_status(
        dataset=dataset,
        config=config,
        coverage=coverage,
        extra_invalid_reasons=extra_reasons,
    )

    missing_by_item = {
        it.item_id: list(it.validation.missing_annotations)
        for it in dataset.items
        if it.validation.missing_annotations
    }
    invalid_by_item: Dict[str, Dict[str, Any]] = {}
    for it in dataset.items:
        if (
            it.validation.invalid_fields
            or it.validation.decode_errors
            or it.validation.unsafe_paths
            or it.item_id in extra_invalid_items
        ):
            invalid_by_item[it.item_id] = {
                "invalid_fields": list(it.validation.invalid_fields),
                "decode_errors": list(it.validation.decode_errors),
                "unsafe_paths": list(it.validation.unsafe_paths),
                "metric_invalids": extra_invalid_items.get(it.item_id, []),
            }

    report: Dict[str, Any] = {
        "schema_version": "pose_eval_validate_report/v1",
        "status": status,
        "synthetic": dataset.synthetic,
        "synthetic_embedding_refs": _sanitize_json(list(dataset.synthetic_embedding_refs)),
        "not_accepted_reasons": reasons,
        "warnings": warnings,
        "counts": {
            "total": len(dataset.items),
            "calib": sum(1 for it in dataset.items if it.split == "calib"),
            "test": sum(1 for it in dataset.items if it.split == "test"),
        },
        "leakage": {
            "cross_split_subject_group": dataset.cross_split_leakage,
            "duplicate_sha256": dataset.duplicate_sha256_leakage,
        },
        "ahash_near_duplicates": dataset.ahash_near_duplicates,
        "missing_annotations_by_item": missing_by_item,
        "invalid_items": invalid_by_item,
        "scenario_coverage": coverage,
    }

    if out_dir is not None:
        _write_json(out_dir / "validate_report.json", report)
        (out_dir / "validate_report.md").write_text(
            _render_validate_md(report), encoding="utf-8"
        )

    if dataset.unsafe_paths:
        return report, EXIT_ERROR
    return report, (EXIT_ACCEPTED if status == "ACCEPTED" else EXIT_NOT_ACCEPTED)


def _summarize_decisions(decisions: Sequence[GateDecision]) -> Dict[str, Any]:
    n = len(decisions)
    passed = sum(1 for d in decisions if d.passed)
    rejected = n - passed
    invalid = sum(1 for d in decisions if d.is_invalid)
    reason_counts: Dict[str, int] = {}
    for d in decisions:
        for r in d.rejection_reasons:
            reason_counts[r] = reason_counts.get(r, 0) + 1

    metric_stats: Dict[str, Dict[str, Any]] = {}
    for mk in METRIC_KEYS:
        vals: List[float] = []
        for d in decisions:
            if d.metrics is None:
                continue
            mv = d.metrics.get_metric(mk)
            if mv is not None and mv.status == "valid" and mv.value is not None and math.isfinite(mv.value):
                vals.append(mv.value)
        metric_stats[mk] = {
            "valid_n": len(vals),
            "median": _percentile(vals, 0.5),
            "p10": _percentile(vals, 0.1),
            "p90": _percentile(vals, 0.9),
        }

    return {
        "n": n,
        "passed": passed,
        "rejected": rejected,
        "pass_rate": (passed / float(n)) if n else None,
        "invalid": invalid,
        "rejection_reasons": dict(sorted(reason_counts.items())),
        "metrics": metric_stats,
    }


def _summarize_pairwise(
    pairs: Sequence[Tuple[GateDecision, GateDecision]],
) -> Dict[str, Any]:
    n_paired = len(pairs)
    cand_wins = 0
    base_wins = 0
    ties = 0
    both_rejected = 0
    both_passed = 0
    cand_only_passed = 0
    base_only_passed = 0

    deltas: Dict[str, List[float]] = {mk: [] for mk in METRIC_KEYS}

    for base_d, cand_d in pairs:
        if cand_d.passed and not base_d.passed:
            cand_only_passed += 1
            cand_wins += 1
        elif base_d.passed and not cand_d.passed:
            base_only_passed += 1
            base_wins += 1
        elif not cand_d.passed and not base_d.passed:
            both_rejected += 1
        else:
            both_passed += 1
            assert cand_d.rank_score is not None and base_d.rank_score is not None
            diff_score = cand_d.rank_score - base_d.rank_score
            if diff_score > 1e-9:
                cand_wins += 1
            elif diff_score < -1e-9:
                base_wins += 1
            else:
                ties += 1

        if base_d.metrics and cand_d.metrics:
            for mk in METRIC_KEYS:
                bm = base_d.metrics.get_metric(mk)
                cm = cand_d.metrics.get_metric(mk)
                if (
                    bm is not None
                    and cm is not None
                    and bm.status == "valid"
                    and cm.status == "valid"
                    and bm.value is not None
                    and cm.value is not None
                    and math.isfinite(bm.value)
                    and math.isfinite(cm.value)
                ):
                    deltas[mk].append(cm.value - bm.value)

    metric_deltas: Dict[str, Dict[str, Any]] = {}
    for mk in METRIC_KEYS:
        ds = deltas[mk]
        metric_deltas[mk] = {
            "paired_n": len(ds),
            "median_delta": _percentile(ds, 0.5),
            "p10_delta": _percentile(ds, 0.1),
        }

    return {
        "n_paired": n_paired,
        "candidate_wins": cand_wins,
        "baseline_wins": base_wins,
        "ties": ties,
        "both_passed": both_passed,
        "both_rejected": both_rejected,
        "candidate_only_passed": cand_only_passed,
        "baseline_only_passed": base_only_passed,
        "metric_deltas": metric_deltas,
    }


def _fmt_num(val: Optional[float], digits: int = 4) -> str:
    if val is None or not math.isfinite(val):
        return "-"
    return f"{val:.{digits}f}"


def _render_compare_md(report: Dict[str, Any]) -> str:
    status = report["status"]
    banner = "ACCEPTED" if status == "ACCEPTED" else "未驗收 NOT_ACCEPTED"
    base_ver = report["baseline"]
    cand_ver = report["candidate"]

    lines: List[str] = [
        f"# ePhotoFrame 修姿離線驗收比較報告 — {banner}",
        "",
    ]
    if report.get("synthetic"):
        lines.extend(
            [
                "> **警告：本報告使用合成資料（SYNTHETIC DATA），僅證明工具流程可跑通，絕不代表真實圖片模型驗收。**",
                "",
            ]
        )

    lines.extend(
        [
            f"- **驗收狀態**: `{banner}`",
            f"- **比較版本**: baseline=`{base_ver}` vs candidate=`{cand_ver}`",
            f"- **資料集項目數**: total={report['counts']['total']}, calib={report['counts']['calib']}, test={report['counts']['test']}",
            f"- **是否合成資料**: `{report['synthetic']}`",
            "",
        ]
    )

    if report["not_accepted_reasons"]:
        lines.append("## 未驗收原因")
        for r in report["not_accepted_reasons"]:
            lines.append(f"- `{r}`")
        lines.append("")

    if report["warnings"]:
        lines.append("## 警告")
        for w in report["warnings"]:
            lines.append(f"- {w}")
        lines.append("")

    lines.append("## 整體比較摘要（一票否決後排名）")
    lines.append("| 版本 | N | 通過 | 拒收 | Invalid | 通過率 |")
    lines.append("| --- | ---: | ---: | ---: | ---: | ---: |")
    for ver in (base_ver, cand_ver):
        vs = report["version_summary"][ver]
        lines.append(
            f"| {ver} | {vs['n']} | {vs['passed']} | {vs['rejected']} | "
            f"{vs['invalid']} | {_fmt_num(vs['pass_rate'], 3)} |"
        )
    lines.append("")

    pw = report["pairwise_overall"]
    lines.append(
        f"- **成對勝負（{cand_ver} vs {base_ver}）**: "
        f"candidate勝={pw['candidate_wins']}, baseline勝={pw['baseline_wins']}, "
        f"平手={pw['ties']}, 雙方拒收={pw['both_rejected']}"
    )
    lines.append("")

    lines.append("## 版本 × 模式 × 情境明細")
    lines.append(
        "| 版本 | 模式 | 情境 | N | 通過 | 拒收 | Invalid | bg_psnr p50/p10 | face_cos p50/p10 | cloth_cos p50/p10 | PCK改善 p50/p10 | OKS改善 p50/p10 | 漂移 p50/p10 | 拒收原因 |"
    )
    lines.append(
        "| --- | --- | --- | ---: | ---: | ---: | ---: | --- | --- | --- | --- | --- | --- | --- |"
    )
    for row in report["by_version_mode_scenario"]:
        ms = row["metrics"]
        reasons_str = ", ".join(
            f"{k}:{v}" for k, v in row["rejection_reasons"].items()
        ) or "-"
        lines.append(
            f"| {row['version']} | {row['mode']} | {row['scenario']} | "
            f"{row['n']} | {row['passed']} | {row['rejected']} | {row['invalid']} | "
            f"{_fmt_num(ms['bg_psnr']['median'], 2)}/{_fmt_num(ms['bg_psnr']['p10'], 2)} | "
            f"{_fmt_num(ms['face_cosine']['median'])}/{_fmt_num(ms['face_cosine']['p10'])} | "
            f"{_fmt_num(ms['clothing_cosine']['median'])}/{_fmt_num(ms['clothing_cosine']['p10'])} | "
            f"{_fmt_num(ms['pose_pck_improvement']['median'])}/{_fmt_num(ms['pose_pck_improvement']['p10'])} | "
            f"{_fmt_num(ms['pose_oks_improvement']['median'])}/{_fmt_num(ms['pose_oks_improvement']['p10'])} | "
            f"{_fmt_num(ms['support_drift']['median'])}/{_fmt_num(ms['support_drift']['p10'])} | "
            f"{reasons_str} |"
        )
    lines.append("")

    lines.append("## 模式 × 情境成對差異（candidate − baseline）")
    lines.append(
        "| 模式 | 情境 | N | cand勝 | base勝 | 雙方拒收 | Δbg_psnr p50 | Δface_cos p50 | ΔPCK p50 | ΔOKS p50 | Δ漂移 p50 |"
    )
    lines.append(
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"
    )
    for row in report["pairwise_by_mode_scenario"]:
        md = row["metric_deltas"]
        lines.append(
            f"| {row['mode']} | {row['scenario']} | {row['n_paired']} | "
            f"{row['candidate_wins']} | {row['baseline_wins']} | {row['both_rejected']} | "
            f"{_fmt_num(md['bg_psnr']['median_delta'], 2)} | "
            f"{_fmt_num(md['face_cosine']['median_delta'])} | "
            f"{_fmt_num(md['pose_pck_improvement']['median_delta'])} | "
            f"{_fmt_num(md['pose_oks_improvement']['median_delta'])} | "
            f"{_fmt_num(md['support_drift']['median_delta'])} |"
        )
    lines.append("")

    lines.append("## 情境覆蓋表")
    lines.append("| 情境 | calib | test | total | 最少需求 (test) | 狀態 |")
    lines.append("| --- | ---: | ---: | ---: | ---: | --- |")
    for row in report["scenario_coverage"]["rows"]:
        lines.append(
            f"| {row['scenario']} | {row['calib_count']} | {row['test_count']} | "
            f"{row['total_count']} | {row['required_min_test']} | {row['status']} |"
        )
    if report["scenario_coverage"]["missing_scenarios"]:
        lines.append(
            f"\n- **缺少情境**: {', '.join(report['scenario_coverage']['missing_scenarios'])}"
        )
    if report["scenario_coverage"]["insufficient_scenarios"]:
        lines.append(
            f"- **數量不足情境**: {', '.join(report['scenario_coverage']['insufficient_scenarios'])}"
        )
    lines.append("")

    return "\n".join(lines) + "\n"


def run_compare(
    dataset_dir: Path,
    config_path: Path,
    baseline: str,
    candidate: str,
    out_dir: Path,
    allow_synthetic: bool = False,
    sips_bin: str = DEFAULT_SIPS_BIN,
) -> Tuple[Dict[str, Any], int]:
    """Run baseline vs candidate comparison and write report.json + report.md."""
    ensure_safe_output_dir(out_dir)

    from .gates import load_config

    config = load_config(config_path)
    dataset = load_dataset(
        dataset_dir=dataset_dir,
        allow_synthetic=allow_synthetic,
        sips_bin=sips_bin,
        ahash_max_hamming=config.ahash_max_hamming,
        decode_images=True,
    )

    if dataset.unsafe_paths:
        raise ValueError(f"Dataset contains forbidden unsafe paths: {dataset.unsafe_paths}")

    available_versions = {ver for it in dataset.items for ver in it.candidate_rels}
    if baseline not in available_versions:
        raise ValueError(f"Baseline version {baseline!r} not found in dataset candidates")
    if candidate not in available_versions:
        raise ValueError(f"Candidate version {candidate!r} not found in dataset candidates")

    decisions_by_ver: Dict[str, List[GateDecision]] = {baseline: [], candidate: []}
    paired_decisions: List[Tuple[LoadedItem, GateDecision, GateDecision]] = []

    for item in dataset.items:
        ver_dec: Dict[str, GateDecision] = {}
        for ver in (baseline, candidate):
            m = evaluate_candidate_metrics(
                item=item,
                version=ver,
                dataset=dataset,
                pck_alpha=config.pck_alpha,
                min_mask_pixels=config.min_mask_pixels,
                color_only_min_raw_diff=config.color_only_min_raw_diff,
                color_only_max_norm_residual=config.color_only_max_norm_residual,
                color_only_max_pose_delta=config.color_only_max_pose_delta,
            )
            dec = evaluate_gates(item=item, version=ver, metrics=m, config=config)
            decisions_by_ver[ver].append(dec)
            ver_dec[ver] = dec
        paired_decisions.append((item, ver_dec[baseline], ver_dec[candidate]))

    coverage = compute_scenario_coverage(dataset.items, config.min_scenario_counts)
    extra_reasons: List[str] = []
    if any(d.is_invalid for d in decisions_by_ver[baseline] + decisions_by_ver[candidate]):
        extra_reasons.append("invalid_candidate_or_metric_detected")

    status, not_accepted_reasons, warnings = _collect_acceptance_status(
        dataset=dataset,
        config=config,
        coverage=coverage,
        extra_invalid_reasons=extra_reasons,
    )

    version_summary = {
        ver: _summarize_decisions(decisions_by_ver[ver])
        for ver in (baseline, candidate)
    }

    # Group by (version, mode, scenario) and (mode, scenario)
    vms_groups: Dict[Tuple[str, str, str], List[GateDecision]] = {}
    ms_pairs: Dict[Tuple[str, str], List[Tuple[GateDecision, GateDecision]]] = {}

    for item, base_d, cand_d in paired_decisions:
        mode_key = item.mode or "<unknown_mode>"
        sc_list = item.scenarios if item.scenarios else ["<none>"]
        for sc in sc_list:
            vms_groups.setdefault((baseline, mode_key, sc), []).append(base_d)
            vms_groups.setdefault((candidate, mode_key, sc), []).append(cand_d)
            ms_pairs.setdefault((mode_key, sc), []).append((base_d, cand_d))

    by_vms_rows: List[Dict[str, Any]] = []
    for (ver, mode_key, sc_key) in sorted(vms_groups.keys()):
        summary = _summarize_decisions(vms_groups[(ver, mode_key, sc_key)])
        summary["version"] = ver
        summary["mode"] = mode_key
        summary["scenario"] = sc_key
        by_vms_rows.append(summary)

    pairwise_ms_rows: List[Dict[str, Any]] = []
    for (mode_key, sc_key) in sorted(ms_pairs.keys()):
        pw = _summarize_pairwise(ms_pairs[(mode_key, sc_key)])
        pw["mode"] = mode_key
        pw["scenario"] = sc_key
        pairwise_ms_rows.append(pw)

    pairwise_overall = _summarize_pairwise(
        [(b, c) for _, b, c in paired_decisions]
    )

    ranked_passed: Dict[str, List[Dict[str, Any]]] = {}
    rejected_items: Dict[str, List[Dict[str, Any]]] = {}
    for ver in (baseline, candidate):
        passed_list = [d for d in decisions_by_ver[ver] if d.passed]
        passed_list.sort(
            key=lambda d: (-(d.rank_score if d.rank_score is not None else -1e9), d.item_id)
        )
        ranked_passed[ver] = [
            {
                "rank": rank_idx + 1,
                "item_id": d.item_id,
                "mode": d.mode,
                "rank_score": d.rank_score,
            }
            for rank_idx, d in enumerate(passed_list)
        ]
        rejected_items[ver] = [
            {
                "item_id": d.item_id,
                "mode": d.mode,
                "is_invalid": d.is_invalid,
                "rejection_reasons": d.rejection_reasons,
            }
            for d in decisions_by_ver[ver]
            if not d.passed
        ]

    report: Dict[str, Any] = {
        "schema_version": "pose_eval_compare_report/v1",
        "status": status,
        "synthetic": dataset.synthetic,
        "synthetic_embedding_refs": _sanitize_json(list(dataset.synthetic_embedding_refs)),
        "baseline": baseline,
        "candidate": candidate,
        "models": config.models,
        "not_accepted_reasons": not_accepted_reasons,
        "warnings": warnings,
        "counts": {
            "total": len(dataset.items),
            "calib": sum(1 for it in dataset.items if it.split == "calib"),
            "test": sum(1 for it in dataset.items if it.split == "test"),
        },
        "leakage": {
            "cross_split_subject_group": dataset.cross_split_leakage,
            "duplicate_sha256": dataset.duplicate_sha256_leakage,
        },
        "ahash_near_duplicates": dataset.ahash_near_duplicates,
        "version_summary": version_summary,
        "pairwise_overall": pairwise_overall,
        "by_version_mode_scenario": by_vms_rows,
        "pairwise_by_mode_scenario": pairwise_ms_rows,
        "scenario_coverage": coverage,
        "ranked_passed": ranked_passed,
        "rejected_items": rejected_items,
    }

    out_dir.mkdir(parents=True, exist_ok=True)
    _write_json(out_dir / "report.json", report)
    (out_dir / "report.md").write_text(_render_compare_md(report), encoding="utf-8")

    return report, (EXIT_ACCEPTED if status == "ACCEPTED" else EXIT_NOT_ACCEPTED)
