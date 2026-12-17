"""Dataset loading, path safety, schema validation, and leakage detection."""

from __future__ import annotations

import json
import math
import os
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath, PureWindowsPath
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple

from .png import (
    DEFAULT_SIPS_BIN,
    DecodedImage,
    ImageDecodeError,
    ahash_hamming,
    compute_ahash,
    load_image,
    sha256_file,
)

SCHEMA_VERSION = "pose_eval/v1"
MODES: Tuple[str, ...] = ("posture_correct", "pose_optimize", "smart_beauty")
SPLITS: Tuple[str, ...] = ("calib", "test")
SCENARIOS: Tuple[str, ...] = (
    "frontal",
    "profile",
    "sitting",
    "standing",
    "leaning",
    "holding_object",
    "geometric_background",
    "striped_clothing",
    "harsh_side_light",
    "wide_angle",
    "multi_person",
    "occlusion",
    "small_face",
    "expected_skip",
)
VETO_FIELDS: Tuple[str, ...] = (
    "finger_joints",
    "proportion_floating",
    "object_integrity",
    "lighting_shadow",
    "composition_background",
    "micro_expression",
)
VETO_VALUES: Tuple[str, ...] = ("pass", "fail", "unknown")
# Defined locally rather than importing synth.py to avoid circular imports.
SYNTHETIC_EMBEDDING_MODELS: Tuple[str, ...] = ("synthetic-random-v0",)


class DatasetSecurityError(ValueError):
    """Raised when dataset or output violates repo-boundary or path rules."""


class UnsafePathError(DatasetSecurityError):
    """Raised when a manifest path is absolute, contains '..', or escapes dataset dir."""


@dataclass
class EmbeddingRecord:
    """Loaded embedding vector with metadata and validation state."""

    model: Optional[str]
    dim: Optional[int]
    vector: Optional[List[Any]]
    source_path: Optional[str] = None
    missing: bool = False
    error: Optional[str] = None


@dataclass
class VetoRecord:
    """Loaded veto judgments for one candidate version."""

    values: Dict[str, Optional[str]] = field(default_factory=dict)
    sources: Dict[str, Optional[str]] = field(default_factory=dict)
    missing_fields: List[str] = field(default_factory=list)
    invalid_fields: List[str] = field(default_factory=list)


@dataclass
class PoseKeypoints:
    """COCO-17 body keypoints and optional 21-point hand keypoints."""

    body: Optional[List[Tuple[float, float, int]]] = None
    left_hand: Optional[List[Tuple[float, float, int]]] = None
    right_hand: Optional[List[Tuple[float, float, int]]] = None
    error: Optional[str] = None


@dataclass
class ItemValidation:
    """Validation diagnostics for a single dataset item."""

    item_id: str
    missing_annotations: List[str] = field(default_factory=list)
    invalid_fields: List[str] = field(default_factory=list)
    unsafe_paths: List[str] = field(default_factory=list)
    decode_errors: List[str] = field(default_factory=list)
    warnings: List[str] = field(default_factory=list)


@dataclass
class LoadedItem:
    """Normalized dataset item with resolved/validated metadata and cached paths."""

    raw: Dict[str, Any]
    item_id: str
    subject_group: Optional[str]
    split: Optional[str]
    mode: Optional[str]
    scenarios: List[str]
    license_info: Dict[str, Any]
    original_rel: Optional[str]
    original_path: Optional[Path]
    candidate_rels: Dict[str, str]
    candidate_paths: Dict[str, Path]
    preserve_mask_rel: Optional[str]
    preserve_mask_path: Optional[Path]
    keypoints_orig: Optional[PoseKeypoints]
    keypoints_target: Optional[PoseKeypoints]
    keypoints_candidates: Dict[str, PoseKeypoints]
    support_orig: Optional[Dict[str, Tuple[float, float, int]]]
    support_candidates: Dict[str, Optional[Dict[str, Tuple[float, float, int]]]]
    embeddings_orig: Dict[str, EmbeddingRecord]
    embeddings_candidates: Dict[str, Dict[str, EmbeddingRecord]]
    vetos: Dict[str, VetoRecord]
    person_bbox: Optional[Tuple[float, float, float, float]]
    person_area: Optional[float]
    person_height: Optional[float]
    validation: ItemValidation


@dataclass
class DatasetLoadResult:
    """Complete loaded dataset and structural/leakage/coverage validation summary."""

    dataset_dir: Path
    schema_version: Optional[str]
    synthetic: bool
    items: List[LoadedItem]
    global_errors: List[str] = field(default_factory=list)
    unsafe_paths: List[str] = field(default_factory=list)
    duplicate_ids: List[str] = field(default_factory=list)
    cross_split_leakage: List[Dict[str, Any]] = field(default_factory=list)
    duplicate_sha256_leakage: List[Dict[str, Any]] = field(default_factory=list)
    ahash_near_duplicates: List[Dict[str, Any]] = field(default_factory=list)
    synthetic_embedding_refs: List[Dict[str, Any]] = field(default_factory=list)
    warnings: List[str] = field(default_factory=list)
    decoded_images: Dict[Path, DecodedImage] = field(default_factory=dict)
    decode_failures: Dict[Path, str] = field(default_factory=dict)
    image_sha256: Dict[Path, str] = field(default_factory=dict)
    image_ahash: Dict[Path, int] = field(default_factory=dict)

    @property
    def has_leakage(self) -> bool:
        return bool(self.cross_split_leakage or self.duplicate_sha256_leakage)

    @property
    def has_missing_annotations(self) -> bool:
        return any(item.validation.missing_annotations for item in self.items)

    @property
    def has_invalid_items(self) -> bool:
        return any(
            item.validation.invalid_fields or item.validation.decode_errors
            for item in self.items
        )


def is_within_git_repo(path: Path) -> Optional[Path]:
    """Return the enclosing git repository root if path lies inside one, else None."""
    abs_path = Path(os.path.abspath(str(path)))
    candidates: List[Path] = [abs_path]

    # Also check resolved ancestors in case a symlink enters a git repository.
    probe = abs_path
    while not probe.exists() and probe.parent != probe:
        probe = probe.parent
    if probe.exists():
        candidates.append(probe.resolve())

    for base in candidates:
        for anc in (base, *base.parents):
            if (anc / ".git").exists():
                return anc
    return None


def ensure_safe_dataset_dir(
    dataset_dir: Path,
    allow_synthetic: bool = False,
    manifest_data: Optional[Dict[str, Any]] = None,
) -> None:
    """Refuse datasets located inside a git repository unless synthetic + flag."""
    repo_root = is_within_git_repo(dataset_dir)
    if repo_root is None:
        return
    if not allow_synthetic:
        raise DatasetSecurityError(
            f"Refusing dataset inside git repository ({repo_root}): {dataset_dir}. "
            "Move dataset outside the repository or use synthetic temp output with --allow-synthetic."
        )
    if manifest_data is not None and manifest_data.get("synthetic") is not True:
        raise DatasetSecurityError(
            f"Refusing non-synthetic dataset inside git repository ({repo_root}) even with --allow-synthetic."
        )


def ensure_safe_output_dir(out_dir: Path) -> None:
    """Refuse output directories inside a git repository unless under scripts/pose_eval/out/."""
    repo_root = is_within_git_repo(out_dir)
    if repo_root is None:
        return
    allowed_out = (repo_root / "scripts" / "pose_eval" / "out").resolve()
    resolved_out = Path(os.path.abspath(str(out_dir))).resolve()
    if resolved_out == allowed_out or allowed_out in resolved_out.parents:
        return
    raise DatasetSecurityError(
        f"Refusing output directory inside git repository ({repo_root}): {out_dir}. "
        "Choose an external path or a directory under scripts/pose_eval/out/."
    )


def resolve_safe_relative_path(dataset_dir: Path, raw_path: Any) -> Path:
    """Validate that raw_path is a safe relative path inside dataset_dir and exists."""
    if not isinstance(raw_path, str) or not raw_path.strip():
        raise UnsafePathError(f"Path must be a non-empty relative string, got {raw_path!r}")

    text = raw_path.strip()
    if "\x00" in text or "://" in text or text.startswith("~"):
        raise UnsafePathError(f"Disallowed path syntax: {raw_path!r}")
    if "\\" in text:
        raise UnsafePathError(f"Backslashes are not allowed in relative paths: {raw_path!r}")
    if os.path.isabs(text) or PurePosixPath(text).is_absolute() or PureWindowsPath(text).is_absolute():
        raise UnsafePathError(f"Absolute paths are forbidden: {raw_path!r}")

    parts = PurePosixPath(text).parts
    if any(part in ("..", "") for part in parts):
        raise UnsafePathError(f"Parent traversal ('..') is forbidden: {raw_path!r}")
    if parts[0].endswith(":"):
        raise UnsafePathError(f"Drive-prefixed paths are forbidden: {raw_path!r}")

    dataset_root = dataset_dir.resolve()
    candidate = (dataset_root / text).resolve()
    if candidate != dataset_root and dataset_root not in candidate.parents:
        raise UnsafePathError(f"Path escapes dataset directory: {raw_path!r}")
    if not candidate.is_file():
        raise FileNotFoundError(f"Referenced file does not exist: {raw_path!r}")
    return candidate


def _is_finite_number(val: Any) -> bool:
    return isinstance(val, (int, float)) and not isinstance(val, bool) and math.isfinite(val)


def _parse_keypoint_list(
    raw_list: Any,
    expected_len: int,
    label: str,
) -> Tuple[Optional[List[Tuple[float, float, int]]], Optional[str]]:
    if not isinstance(raw_list, list):
        return None, f"{label}: expected list of {expected_len} keypoints"
    if len(raw_list) != expected_len:
        return None, f"{label}: expected {expected_len} keypoints, got {len(raw_list)}"
    parsed: List[Tuple[float, float, int]] = []
    for idx, pt in enumerate(raw_list):
        if not isinstance(pt, (list, tuple)) or len(pt) != 3:
            return None, f"{label}[{idx}]: expected [x, y, v]"
        x, y, v = pt
        if not _is_finite_number(x) or not _is_finite_number(y):
            return None, f"{label}[{idx}]: non-finite coordinates"
        if not isinstance(v, (int, float)) or isinstance(v, bool) or v not in (0, 1, 2):
            return None, f"{label}[{idx}]: visibility must be 0, 1, or 2"
        parsed.append((float(x), float(y), int(v)))
    return parsed, None


def _parse_pose_keypoints(raw_kp: Any, label: str) -> PoseKeypoints:
    if raw_kp is None:
        return PoseKeypoints(error=f"{label}: missing")
    if isinstance(raw_kp, list):
        body, err = _parse_keypoint_list(raw_kp, 17, f"{label}.body")
        return PoseKeypoints(body=body, error=err)
    if not isinstance(raw_kp, dict):
        return PoseKeypoints(error=f"{label}: expected dict or list")

    raw_body = raw_kp.get("body")
    if raw_body is None:
        return PoseKeypoints(error=f"{label}.body: missing")
    body, err = _parse_keypoint_list(raw_body, 17, f"{label}.body")
    if err:
        return PoseKeypoints(error=err)

    left_hand = None
    if raw_kp.get("left_hand") is not None:
        left_hand, l_err = _parse_keypoint_list(raw_kp["left_hand"], 21, f"{label}.left_hand")
        if l_err:
            return PoseKeypoints(body=body, error=l_err)

    right_hand = None
    if raw_kp.get("right_hand") is not None:
        right_hand, r_err = _parse_keypoint_list(raw_kp["right_hand"], 21, f"{label}.right_hand")
        if r_err:
            return PoseKeypoints(body=body, left_hand=left_hand, error=r_err)

    return PoseKeypoints(body=body, left_hand=left_hand, right_hand=right_hand, error=None)


def _parse_support_points(
    raw_sp: Any, label: str
) -> Tuple[Optional[Dict[str, Tuple[float, float, int]]], Optional[str]]:
    if raw_sp is None:
        return None, f"{label}: missing"
    parsed: Dict[str, Tuple[float, float, int]] = {}
    if isinstance(raw_sp, dict):
        if not raw_sp:
            return None, f"{label}: empty support_points"
        for key, pt in raw_sp.items():
            if not isinstance(key, str) or not key:
                return None, f"{label}: invalid support point name"
            if not isinstance(pt, (list, tuple)) or len(pt) not in (2, 3):
                return None, f"{label}.{key}: expected [x, y] or [x, y, v]"
            if not _is_finite_number(pt[0]) or not _is_finite_number(pt[1]):
                return None, f"{label}.{key}: non-finite coordinates"
            v = 2
            if len(pt) == 3:
                if not isinstance(pt[2], (int, float)) or isinstance(pt[2], bool) or pt[2] not in (0, 1, 2):
                    return None, f"{label}.{key}: visibility must be 0, 1, or 2"
                v = int(pt[2])
            parsed[key] = (float(pt[0]), float(pt[1]), v)
        return parsed, None
    if isinstance(raw_sp, list):
        if not raw_sp:
            return None, f"{label}: empty support_points"
        for idx, pt in enumerate(raw_sp):
            if not isinstance(pt, (list, tuple)) or len(pt) not in (2, 3):
                return None, f"{label}[{idx}]: expected [x, y] or [x, y, v]"
            if not _is_finite_number(pt[0]) or not _is_finite_number(pt[1]):
                return None, f"{label}[{idx}]: non-finite coordinates"
            v = 2
            if len(pt) == 3:
                if not isinstance(pt[2], (int, float)) or isinstance(pt[2], bool) or pt[2] not in (0, 1, 2):
                    return None, f"{label}[{idx}]: visibility must be 0, 1, or 2"
                v = int(pt[2])
            parsed[f"p{idx}"] = (float(pt[0]), float(pt[1]), v)
        return parsed, None
    return None, f"{label}: expected dict or list"


def _load_embedding_payload(
    dataset_dir: Path,
    raw_entry: Any,
    label: str,
    validation: ItemValidation,
) -> EmbeddingRecord:
    if raw_entry is None:
        return EmbeddingRecord(model=None, dim=None, vector=None, missing=True)

    source_path: Optional[str] = None
    payload = raw_entry
    if isinstance(raw_entry, str):
        source_path = raw_entry
        try:
            resolved = resolve_safe_relative_path(dataset_dir, raw_entry)
        except UnsafePathError as exc:
            validation.unsafe_paths.append(f"{label}: {exc}")
            return EmbeddingRecord(
                model=None, dim=None, vector=None, source_path=source_path, error=str(exc)
            )
        except FileNotFoundError as exc:
            validation.missing_annotations.append(label)
            return EmbeddingRecord(
                model=None, dim=None, vector=None, source_path=source_path, missing=True, error=str(exc)
            )
        try:
            payload = json.loads(resolved.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            validation.invalid_fields.append(f"{label}: invalid JSON ({exc})")
            return EmbeddingRecord(
                model=None, dim=None, vector=None, source_path=source_path, error=str(exc)
            )

    if not isinstance(payload, dict):
        validation.invalid_fields.append(f"{label}: expected object with model/dim/vector")
        return EmbeddingRecord(
            model=None, dim=None, vector=None, source_path=source_path, error="invalid payload type"
        )

    model = payload.get("model")
    dim = payload.get("dim")
    vector = payload.get("vector")
    if not isinstance(model, str) or not model.strip():
        return EmbeddingRecord(
            model=None,
            dim=dim if isinstance(dim, int) else None,
            vector=vector if isinstance(vector, list) else None,
            source_path=source_path,
            error=f"{label}.model missing or empty",
        )
    if not isinstance(dim, int) or isinstance(dim, bool) or dim <= 0:
        return EmbeddingRecord(
            model=model,
            dim=None,
            vector=vector if isinstance(vector, list) else None,
            source_path=source_path,
            error=f"{label}.dim invalid",
        )
    if not isinstance(vector, list):
        return EmbeddingRecord(
            model=model,
            dim=dim,
            vector=None,
            source_path=source_path,
            error=f"{label}.vector missing or not list",
        )
    return EmbeddingRecord(
        model=model.strip(),
        dim=dim,
        vector=vector,
        source_path=source_path,
        missing=False,
        error=None,
    )


def _load_embedding_pair(
    dataset_dir: Path,
    raw_pair: Any,
    prefix: str,
    validation: ItemValidation,
) -> Dict[str, EmbeddingRecord]:
    result: Dict[str, EmbeddingRecord] = {}
    if raw_pair is None:
        validation.missing_annotations.append(f"{prefix}.face")
        validation.missing_annotations.append(f"{prefix}.clothing")
        result["face"] = EmbeddingRecord(model=None, dim=None, vector=None, missing=True)
        result["clothing"] = EmbeddingRecord(model=None, dim=None, vector=None, missing=True)
        return result

    pair_obj = raw_pair
    if isinstance(raw_pair, str):
        try:
            resolved = resolve_safe_relative_path(dataset_dir, raw_pair)
            pair_obj = json.loads(resolved.read_text(encoding="utf-8"))
        except UnsafePathError as exc:
            validation.unsafe_paths.append(f"{prefix}: {exc}")
            err = EmbeddingRecord(model=None, dim=None, vector=None, source_path=raw_pair, error=str(exc))
            return {"face": err, "clothing": err}
        except FileNotFoundError as exc:
            validation.missing_annotations.append(f"{prefix}.face")
            validation.missing_annotations.append(f"{prefix}.clothing")
            miss = EmbeddingRecord(model=None, dim=None, vector=None, source_path=raw_pair, missing=True, error=str(exc))
            return {"face": miss, "clothing": miss}
        except (OSError, json.JSONDecodeError) as exc:
            validation.invalid_fields.append(f"{prefix}: invalid JSON ({exc})")
            err = EmbeddingRecord(model=None, dim=None, vector=None, source_path=raw_pair, error=str(exc))
            return {"face": err, "clothing": err}

    if not isinstance(pair_obj, dict):
        validation.invalid_fields.append(f"{prefix}: expected object")
        err = EmbeddingRecord(model=None, dim=None, vector=None, error="invalid embedding container")
        return {"face": err, "clothing": err}

    for kind in ("face", "clothing"):
        rec = _load_embedding_payload(
            dataset_dir, pair_obj.get(kind), f"{prefix}.{kind}", validation
        )
        if rec.missing and f"{prefix}.{kind}" not in validation.missing_annotations:
            validation.missing_annotations.append(f"{prefix}.{kind}")
        result[kind] = rec
    return result


def _is_valid_veto_source(source: Any) -> bool:
    if not isinstance(source, str):
        return False
    if source == "human":
        return True
    if source.startswith("vlm:") and len(source[4:].strip()) > 0:
        return True
    return False


def _parse_veto(raw_veto: Any, ver: str) -> VetoRecord:
    record = VetoRecord()
    if not isinstance(raw_veto, dict):
        record.missing_fields.append(f"veto.{ver}")
        return record

    top_source = raw_veto.get("source")
    for field_name in VETO_FIELDS:
        entry = raw_veto.get(field_name)
        if entry is None:
            record.missing_fields.append(f"veto.{ver}.{field_name}")
            record.values[field_name] = None
            record.sources[field_name] = None
            continue

        if isinstance(entry, dict):
            val = entry.get("value")
            src = entry.get("source", top_source)
        else:
            val = entry
            src = top_source

        if val not in VETO_VALUES:
            record.invalid_fields.append(
                f"veto.{ver}.{field_name}: value must be pass/fail/unknown, got {val!r}"
            )
            record.values[field_name] = None
        else:
            record.values[field_name] = val

        if not _is_valid_veto_source(src):
            if src is None:
                record.missing_fields.append(f"veto.{ver}.{field_name}.source")
            else:
                record.invalid_fields.append(
                    f"veto.{ver}.{field_name}.source: expected 'human' or 'vlm:<model>', got {src!r}"
                )
            record.sources[field_name] = None
        else:
            record.sources[field_name] = src

    return record


def load_dataset(
    dataset_dir: Path,
    allow_synthetic: bool = False,
    sips_bin: str = DEFAULT_SIPS_BIN,
    ahash_max_hamming: int = 4,
    decode_images: bool = True,
) -> DatasetLoadResult:
    """Load and validate an external pose_eval/v1 dataset directory."""
    ds_dir = Path(dataset_dir)
    ensure_safe_dataset_dir(ds_dir, allow_synthetic=allow_synthetic)

    if not ds_dir.is_dir():
        raise DatasetSecurityError(f"Dataset directory does not exist: {ds_dir}")

    manifest_path = ds_dir / "manifest.json"
    if not manifest_path.is_file():
        if is_within_git_repo(ds_dir) is not None:
            raise DatasetSecurityError(
                f"Refusing directory inside git repository without synthetic manifest.json: {ds_dir}"
            )
        raise FileNotFoundError(f"manifest.json not found in {ds_dir}")

    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise ValueError(f"Invalid JSON in manifest.json: {exc}") from exc

    if not isinstance(manifest, dict):
        raise ValueError("manifest.json root must be a JSON object")

    ensure_safe_dataset_dir(ds_dir, allow_synthetic=allow_synthetic, manifest_data=manifest)

    schema_version = manifest.get("schema_version")
    if schema_version != SCHEMA_VERSION:
        raise ValueError(
            f"Unsupported manifest schema_version: {schema_version!r} (expected {SCHEMA_VERSION!r})"
        )

    synthetic = bool(manifest.get("synthetic", False))
    raw_items = manifest.get("items")
    if not isinstance(raw_items, list):
        raise ValueError("manifest.json 'items' must be a list")

    result = DatasetLoadResult(
        dataset_dir=ds_dir,
        schema_version=schema_version,
        synthetic=synthetic,
        items=[],
    )
    if not raw_items:
        result.global_errors.append("manifest 'items' is empty")

    seen_ids: Set[str] = set()
    subject_splits: Dict[str, Set[str]] = {}
    subject_items: Dict[str, List[str]] = {}
    sha_to_items: Dict[str, Set[str]] = {}
    sha_to_paths: Dict[str, List[str]] = {}
    orig_ahash_entries: List[Tuple[str, str, int]] = []

    def _register_image_path(
        item_id: str,
        rel_path: str,
        resolved: Path,
        validation: ItemValidation,
        track_sha: bool,
        track_ahash_label: Optional[str] = None,
    ) -> None:
        if resolved not in result.image_sha256:
            try:
                result.image_sha256[resolved] = sha256_file(resolved)
            except OSError as exc:
                validation.decode_errors.append(f"Unable to hash {rel_path}: {exc}")
                return
        digest = result.image_sha256[resolved]
        if track_sha:
            sha_to_items.setdefault(digest, set()).add(item_id)
            sha_to_paths.setdefault(digest, []).append(f"{item_id}:{rel_path}")

        if decode_images and resolved not in result.decoded_images and resolved not in result.decode_failures:
            try:
                decoded = load_image(resolved, sips_bin=sips_bin)
                result.decoded_images[resolved] = decoded
                result.image_ahash[resolved] = compute_ahash(decoded)
            except ImageDecodeError as exc:
                result.decode_failures[resolved] = str(exc)

        if resolved in result.decode_failures:
            validation.decode_errors.append(f"{rel_path}: {result.decode_failures[resolved]}")
        elif track_ahash_label is not None and resolved in result.image_ahash:
            orig_ahash_entries.append((item_id, digest, result.image_ahash[resolved]))

    for idx, raw in enumerate(raw_items):
        if not isinstance(raw, dict):
            item_id = f"<item[{idx}]>"
            iv = ItemValidation(item_id=item_id, invalid_fields=["item must be an object"])
            result.items.append(
                LoadedItem(
                    raw={},
                    item_id=item_id,
                    subject_group=None,
                    split=None,
                    mode=None,
                    scenarios=[],
                    license_info={},
                    original_rel=None,
                    original_path=None,
                    candidate_rels={},
                    candidate_paths={},
                    preserve_mask_rel=None,
                    preserve_mask_path=None,
                    keypoints_orig=None,
                    keypoints_target=None,
                    keypoints_candidates={},
                    support_orig=None,
                    support_candidates={},
                    embeddings_orig={},
                    embeddings_candidates={},
                    vetos={},
                    person_bbox=None,
                    person_area=None,
                    person_height=None,
                    validation=iv,
                )
            )
            continue

        raw_id = raw.get("id")
        item_id = raw_id.strip() if isinstance(raw_id, str) and raw_id.strip() else f"<item[{idx}]>"
        iv = ItemValidation(item_id=item_id)
        if not isinstance(raw_id, str) or not raw_id.strip():
            iv.missing_annotations.append("id")
        elif item_id in seen_ids:
            result.duplicate_ids.append(item_id)
            iv.invalid_fields.append(f"duplicate id: {item_id}")
        else:
            seen_ids.add(item_id)

        subject_group = raw.get("subject_group")
        if not isinstance(subject_group, str) or not subject_group.strip():
            iv.missing_annotations.append("subject_group")
            subject_group = None
        else:
            subject_group = subject_group.strip()

        split = raw.get("split")
        if split not in SPLITS:
            if split is None:
                iv.missing_annotations.append("split")
            else:
                iv.invalid_fields.append(f"split: {split!r} not in {SPLITS}")
            split = None

        if subject_group is not None and split is not None:
            subject_splits.setdefault(subject_group, set()).add(split)
            subject_items.setdefault(subject_group, []).append(item_id)

        mode = raw.get("mode")
        if mode not in MODES:
            if mode is None:
                iv.missing_annotations.append("mode")
            else:
                iv.invalid_fields.append(f"mode: {mode!r} not in {MODES}")
            mode = None

        raw_scenarios = raw.get("scenarios")
        scenarios: List[str] = []
        if not isinstance(raw_scenarios, list) or not raw_scenarios:
            iv.missing_annotations.append("scenarios")
        else:
            for sc in raw_scenarios:
                if sc not in SCENARIOS:
                    iv.invalid_fields.append(f"scenario: unknown value {sc!r}")
                elif sc not in scenarios:
                    scenarios.append(sc)

        raw_lic = raw.get("license")
        license_info: Dict[str, Any] = {}
        if not isinstance(raw_lic, dict):
            iv.missing_annotations.append("license")
        else:
            license_info = dict(raw_lic)
            src = raw_lic.get("source")
            consent = raw_lic.get("consent")
            lic_id = raw_lic.get("license_id")
            if not isinstance(src, str) or not src.strip():
                iv.missing_annotations.append("license.source")
            if consent is not True:
                if consent is None:
                    iv.missing_annotations.append("license.consent")
                else:
                    iv.invalid_fields.append("license.consent must be true")
            if not isinstance(lic_id, str) or not lic_id.strip():
                iv.missing_annotations.append("license.license_id")

        # Original image path
        original_rel = raw.get("original")
        original_path: Optional[Path] = None
        if original_rel is None:
            iv.missing_annotations.append("original")
        else:
            try:
                original_path = resolve_safe_relative_path(ds_dir, original_rel)
                _register_image_path(
                    item_id, original_rel, original_path, iv, track_sha=True, track_ahash_label="original"
                )
            except UnsafePathError as exc:
                iv.unsafe_paths.append(f"original: {exc}")
                result.unsafe_paths.append(f"{item_id}.original: {exc}")
            except FileNotFoundError:
                iv.missing_annotations.append(f"original (file missing: {original_rel})")

        # Candidates dict
        raw_cands = raw.get("candidates")
        candidate_rels: Dict[str, str] = {}
        candidate_paths: Dict[str, Path] = {}
        if not isinstance(raw_cands, dict) or not raw_cands:
            iv.missing_annotations.append("candidates")
        else:
            for ver, rel in raw_cands.items():
                if not isinstance(ver, str) or not ver.strip():
                    iv.invalid_fields.append("candidates contains empty version key")
                    continue
                if rel is None:
                    iv.missing_annotations.append(f"candidates.{ver}")
                    continue
                try:
                    cpath = resolve_safe_relative_path(ds_dir, rel)
                    candidate_rels[ver] = rel
                    candidate_paths[ver] = cpath
                    _register_image_path(item_id, rel, cpath, iv, track_sha=True)
                except UnsafePathError as exc:
                    iv.unsafe_paths.append(f"candidates.{ver}: {exc}")
                    result.unsafe_paths.append(f"{item_id}.candidates.{ver}: {exc}")
                except FileNotFoundError:
                    iv.missing_annotations.append(f"candidates.{ver} (file missing: {rel})")

        # Preserve mask
        preserve_mask_rel = raw.get("preserve_mask")
        preserve_mask_path: Optional[Path] = None
        if preserve_mask_rel is None:
            iv.missing_annotations.append("preserve_mask")
        else:
            try:
                preserve_mask_path = resolve_safe_relative_path(ds_dir, preserve_mask_rel)
                _register_image_path(item_id, preserve_mask_rel, preserve_mask_path, iv, track_sha=False)
            except UnsafePathError as exc:
                iv.unsafe_paths.append(f"preserve_mask: {exc}")
                result.unsafe_paths.append(f"{item_id}.preserve_mask: {exc}")
            except FileNotFoundError:
                iv.missing_annotations.append(f"preserve_mask (file missing: {preserve_mask_rel})")

        # Keypoints
        raw_kp = raw.get("keypoints")
        kp_orig: Optional[PoseKeypoints] = None
        kp_target: Optional[PoseKeypoints] = None
        kp_cands: Dict[str, PoseKeypoints] = {}
        if not isinstance(raw_kp, dict):
            iv.missing_annotations.append("keypoints")
        else:
            if "original" not in raw_kp or raw_kp.get("original") is None:
                iv.missing_annotations.append("keypoints.original")
            else:
                kp_orig = _parse_pose_keypoints(raw_kp.get("original"), "keypoints.original")
                if kp_orig.error:
                    iv.invalid_fields.append(kp_orig.error)

            if "target" not in raw_kp or raw_kp.get("target") is None:
                iv.missing_annotations.append("keypoints.target")
            else:
                kp_target = _parse_pose_keypoints(raw_kp.get("target"), "keypoints.target")
                if kp_target.error:
                    iv.invalid_fields.append(kp_target.error)

            raw_kp_cands = raw_kp.get("candidates")
            if not isinstance(raw_kp_cands, dict):
                iv.missing_annotations.append("keypoints.candidates")
            else:
                for ver in candidate_rels:
                    if ver not in raw_kp_cands or raw_kp_cands.get(ver) is None:
                        iv.missing_annotations.append(f"keypoints.candidates.{ver}")
                    else:
                        parsed_kp = _parse_pose_keypoints(
                            raw_kp_cands.get(ver), f"keypoints.candidates.{ver}"
                        )
                        kp_cands[ver] = parsed_kp
                        if parsed_kp.error:
                            iv.invalid_fields.append(parsed_kp.error)

        # Support points
        raw_sp = raw.get("support_points")
        support_orig: Optional[Dict[str, Tuple[float, float, int]]] = None
        support_cands: Dict[str, Optional[Dict[str, Tuple[float, float, int]]]] = {}
        if not isinstance(raw_sp, dict):
            iv.missing_annotations.append("support_points")
        else:
            if "original" not in raw_sp or raw_sp.get("original") is None:
                iv.missing_annotations.append("support_points.original")
            else:
                support_orig, sp_err = _parse_support_points(
                    raw_sp.get("original"), "support_points.original"
                )
                if sp_err:
                    iv.invalid_fields.append(sp_err)

            raw_sp_cands = raw_sp.get("candidates")
            if not isinstance(raw_sp_cands, dict):
                iv.missing_annotations.append("support_points.candidates")
            else:
                for ver in candidate_rels:
                    if ver not in raw_sp_cands or raw_sp_cands.get(ver) is None:
                        iv.missing_annotations.append(f"support_points.candidates.{ver}")
                    else:
                        parsed_sp, sp_cerr = _parse_support_points(
                            raw_sp_cands.get(ver), f"support_points.candidates.{ver}"
                        )
                        support_cands[ver] = parsed_sp
                        if sp_cerr:
                            iv.invalid_fields.append(sp_cerr)

        # Embeddings
        raw_emb = raw.get("embeddings")
        emb_orig: Dict[str, EmbeddingRecord] = {}
        emb_cands: Dict[str, Dict[str, EmbeddingRecord]] = {}
        if not isinstance(raw_emb, dict):
            iv.missing_annotations.append("embeddings")
        else:
            emb_orig = _load_embedding_pair(
                ds_dir, raw_emb.get("original"), "embeddings.original", iv
            )
            raw_emb_cands = raw_emb.get("candidates")
            if not isinstance(raw_emb_cands, dict):
                iv.missing_annotations.append("embeddings.candidates")
            else:
                for ver in candidate_rels:
                    emb_cands[ver] = _load_embedding_pair(
                        ds_dir,
                        raw_emb_cands.get(ver),
                        f"embeddings.candidates.{ver}",
                        iv,
                    )

        embedding_groups: List[Tuple[str, Dict[str, EmbeddingRecord]]] = [
            ("embeddings.original", emb_orig)
        ]
        for ver, pair in emb_cands.items():
            embedding_groups.append((f"embeddings.candidates.{ver}", pair))
        for prefix, pair in embedding_groups:
            for kind, rec in pair.items():
                if isinstance(rec.model, str) and rec.model.strip().lower() in SYNTHETIC_EMBEDDING_MODELS:
                    result.synthetic_embedding_refs.append(
                        {
                            "item_id": item_id,
                            "field": f"{prefix}.{kind}",
                            "model": rec.model.strip(),
                        }
                    )

        # Veto
        raw_vetos = raw.get("veto")
        vetos: Dict[str, VetoRecord] = {}
        if not isinstance(raw_vetos, dict):
            iv.missing_annotations.append("veto")
        else:
            for ver in candidate_rels:
                vrec = _parse_veto(raw_vetos.get(ver), ver)
                vetos[ver] = vrec
                iv.missing_annotations.extend(vrec.missing_fields)
                iv.invalid_fields.extend(vrec.invalid_fields)

        # Optional person box / area / height metadata
        person_bbox = None
        raw_bbox = raw.get("person_bbox")
        if (
            isinstance(raw_bbox, (list, tuple))
            and len(raw_bbox) == 4
            and all(_is_finite_number(v) for v in raw_bbox)
            and raw_bbox[2] > 0
            and raw_bbox[3] > 0
        ):
            person_bbox = (
                float(raw_bbox[0]),
                float(raw_bbox[1]),
                float(raw_bbox[2]),
                float(raw_bbox[3]),
            )
        raw_area = raw.get("person_area")
        person_area = float(raw_area) if _is_finite_number(raw_area) and raw_area > 0 else None
        raw_height = raw.get("person_height")
        person_height = float(raw_height) if _is_finite_number(raw_height) and raw_height > 0 else None

        result.items.append(
            LoadedItem(
                raw=raw,
                item_id=item_id,
                subject_group=subject_group,
                split=split,
                mode=mode,
                scenarios=scenarios,
                license_info=license_info,
                original_rel=original_rel if isinstance(original_rel, str) else None,
                original_path=original_path,
                candidate_rels=candidate_rels,
                candidate_paths=candidate_paths,
                preserve_mask_rel=preserve_mask_rel if isinstance(preserve_mask_rel, str) else None,
                preserve_mask_path=preserve_mask_path,
                keypoints_orig=kp_orig,
                keypoints_target=kp_target,
                keypoints_candidates=kp_cands,
                support_orig=support_orig,
                support_candidates=support_cands,
                embeddings_orig=emb_orig,
                embeddings_candidates=emb_cands,
                vetos=vetos,
                person_bbox=person_bbox,
                person_area=person_area,
                person_height=person_height,
                validation=iv,
            )
        )

    # Cross-split subject_group leakage
    for sg, splits in sorted(subject_splits.items()):
        if len(splits) > 1:
            result.cross_split_leakage.append(
                {
                    "subject_group": sg,
                    "splits": sorted(splits),
                    "item_ids": sorted(subject_items.get(sg, [])),
                }
            )

    # Cross-item duplicate SHA-256 leakage
    for digest, item_ids in sorted(sha_to_items.items()):
        if len(item_ids) > 1:
            result.duplicate_sha256_leakage.append(
                {
                    "sha256": digest,
                    "item_ids": sorted(item_ids),
                    "files": sorted(set(sha_to_paths.get(digest, []))),
                }
            )

    # 8x8 aHash near-duplicate warnings across different items with different SHA-256
    for i in range(len(orig_ahash_entries)):
        id_a, sha_a, hash_a = orig_ahash_entries[i]
        for j in range(i + 1, len(orig_ahash_entries)):
            id_b, sha_b, hash_b = orig_ahash_entries[j]
            if id_a == id_b or sha_a == sha_b:
                continue
            dist = ahash_hamming(hash_a, hash_b)
            if dist <= ahash_max_hamming:
                entry = {
                    "item_a": id_a,
                    "item_b": id_b,
                    "hamming_distance": dist,
                    "threshold": ahash_max_hamming,
                }
                result.ahash_near_duplicates.append(entry)
                result.warnings.append(
                    f"Near-duplicate original images via 8x8 aHash: {id_a} vs {id_b} (distance={dist})"
                )

    if result.duplicate_ids:
        result.global_errors.append(f"Duplicate item IDs: {', '.join(sorted(set(result.duplicate_ids)))}")

    return result
