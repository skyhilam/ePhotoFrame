#!/usr/bin/env python3
"""Offline pose-editing evaluation CLI for ePhotoFrame (Python 3.9+ stdlib only)."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import List, Optional

_SCRIPT_DIR = Path(__file__).resolve().parent
if str(_SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPT_DIR))

from poseeval.dataset import DatasetSecurityError, ensure_safe_output_dir  # noqa: E402
from poseeval.gates import build_default_config  # noqa: E402
from poseeval.png import DEFAULT_SIPS_BIN  # noqa: E402
from poseeval.report import (  # noqa: E402
    EXIT_ACCEPTED,
    EXIT_ERROR,
    run_compare,
    run_validate,
)
from poseeval.synth import generate_synthetic_dataset  # noqa: E402


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="pose_eval.py",
        description="Offline evaluation toolkit for ePhotoFrame pose-editing modes.",
    )
    sub = parser.add_subparsers(dest="subcommand", required=True)

    p_val = sub.add_parser(
        "validate",
        help="Validate external golden dataset manifest, leakage, annotations, and scenario coverage.",
    )
    p_val.add_argument("--dataset", required=True, type=Path, help="External dataset directory.")
    p_val.add_argument("--config", type=Path, default=None, help="Optional evaluation config JSON.")
    p_val.add_argument("--out", type=Path, default=None, help="Optional output directory for validate reports.")
    p_val.add_argument(
        "--allow-synthetic",
        action="store_true",
        help="Allow synthetic dataset directories inside git repo.",
    )
    p_val.add_argument(
        "--sips-bin",
        default=DEFAULT_SIPS_BIN,
        help=f"Path to sips binary (default: {DEFAULT_SIPS_BIN}).",
    )

    p_cmp = sub.add_parser(
        "compare",
        help="Run gated baseline vs candidate comparison and write report.json / report.md.",
    )
    p_cmp.add_argument("--dataset", required=True, type=Path, help="External dataset directory.")
    p_cmp.add_argument("--config", required=True, type=Path, help="Evaluation config JSON.")
    p_cmp.add_argument("--baseline", required=True, help="Baseline candidate version key.")
    p_cmp.add_argument("--candidate", required=True, help="Candidate version key to compare.")
    p_cmp.add_argument("--out", required=True, type=Path, help="Output directory for report.json & report.md.")
    p_cmp.add_argument(
        "--allow-synthetic",
        action="store_true",
        help="Allow synthetic dataset directories inside git repo.",
    )
    p_cmp.add_argument(
        "--sips-bin",
        default=DEFAULT_SIPS_BIN,
        help=f"Path to sips binary (default: {DEFAULT_SIPS_BIN}).",
    )

    p_synth = sub.add_parser(
        "synth",
        help="Generate reproducible synthetic stick-figure dataset (no real faces).",
    )
    p_synth.add_argument("--out", required=True, type=Path, help="Output directory for synthetic dataset.")
    p_synth.add_argument("--n", type=int, default=24, help="Number of synthetic items (default: 24).")
    p_synth.add_argument("--seed", type=int, default=42, help="PRNG seed (default: 42).")

    p_cfg = sub.add_parser(
        "init-config",
        help="Write a default uncalibrated config JSON template (all thresholds null).",
    )
    p_cfg.add_argument("--out", required=True, type=Path, help="Target config JSON file path.")

    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)

    try:
        if args.subcommand == "validate":
            report, code = run_validate(
                dataset_dir=args.dataset,
                config_path=args.config,
                out_dir=args.out,
                allow_synthetic=args.allow_synthetic,
                sips_bin=args.sips_bin,
            )
            print(json.dumps(report, indent=2, ensure_ascii=False))
            return code

        if args.subcommand == "compare":
            report, code = run_compare(
                dataset_dir=args.dataset,
                config_path=args.config,
                baseline=args.baseline,
                candidate=args.candidate,
                out_dir=args.out,
                allow_synthetic=args.allow_synthetic,
                sips_bin=args.sips_bin,
            )
            summary = {
                "status": report["status"],
                "synthetic": report["synthetic"],
                "baseline": report["baseline"],
                "candidate": report["candidate"],
                "not_accepted_reasons": report["not_accepted_reasons"],
                "warnings": report["warnings"],
                "report_json": str(args.out / "report.json"),
                "report_md": str(args.out / "report.md"),
            }
            print(json.dumps(summary, indent=2, ensure_ascii=False))
            return code

        if args.subcommand == "synth":
            info = generate_synthetic_dataset(out_dir=args.out, n=args.n, seed=args.seed)
            print(json.dumps(info, indent=2, ensure_ascii=False))
            return EXIT_ACCEPTED

        if args.subcommand == "init-config":
            out_file: Path = args.out
            ensure_safe_output_dir(out_file.parent)
            out_file.parent.mkdir(parents=True, exist_ok=True)
            out_file.write_text(
                json.dumps(build_default_config(), indent=2, ensure_ascii=False) + "\n",
                encoding="utf-8",
            )
            print(json.dumps({"config": str(out_file)}, indent=2, ensure_ascii=False))
            return EXIT_ACCEPTED

    except (DatasetSecurityError, ValueError, FileNotFoundError) as exc:
        sys.stderr.write(f"Error: {exc}\n")
        return EXIT_ERROR

    return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())
