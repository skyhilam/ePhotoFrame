"""Anonymous randomized A/B blind-test session generator and unblinded scorer."""

from __future__ import annotations

import csv
import json
import math
import os
import random
import re
import secrets
import shutil
from dataclasses import dataclass, field
from pathlib import Path
from statistics import NormalDist
from typing import Any, Dict, List, Optional, Sequence, Tuple, Union

from .dataset import (
    DatasetSecurityError,
    LoadedItem,
    ensure_safe_output_dir,
    load_dataset,
)
from .png import DEFAULT_SIPS_BIN, DecodedImage, encode_png

AB_KEY_SCHEMA_VERSION = "pose_eval_ab_key/v1"
AB_REPORT_SCHEMA_VERSION = "pose_eval_ab_report/v1"

BALLOT_COLUMNS: Tuple[str, ...] = (
    "pair_token",
    "choice",
    "naturalness_left",
    "naturalness_right",
    "notes",
)
VALID_CHOICES: Tuple[str, ...] = ("left", "right", "tie", "both_bad", "invalid")
MIN_NATURALNESS = 1
MAX_NATURALNESS = 5
WILSON_Z_95 = NormalDist().inv_cdf(0.975)

_INT_PATTERN = re.compile(r"^[+-]?\d+$")


@dataclass(frozen=True)
class KeyPairEntry:
    """Single unblinding entry mapping an opaque pair token to versions and item."""

    pair_token: str
    order_index: int
    item_id: str
    left_version: str
    right_version: str
    swapped: bool


@dataclass
class EvaluatedBallot:
    """Parsed and unblinded ballot record for one row in ballot.csv."""

    row_index: int
    pair_token: str
    raw_choice: str
    choice: Optional[str]
    valid: bool
    invalid_reasons: List[str] = field(default_factory=list)
    item_id: Optional[str] = None
    mode: str = "<unknown>"
    scenarios: List[str] = field(default_factory=lambda: ["<unknown>"])
    left_version: Optional[str] = None
    right_version: Optional[str] = None
    swapped: Optional[bool] = None
    outcome: str = "invalid"  # baseline_win | candidate_win | tie | both_bad | invalid
    winner_version: Optional[str] = None
    naturalness_left: Optional[int] = None
    naturalness_right: Optional[int] = None
    naturalness_by_version: Dict[str, int] = field(default_factory=dict)
    notes: str = ""


def _resolve_abs(path: Path) -> Path:
    return Path(os.path.abspath(str(path))).resolve()


def _normalize_seed(seed: Union[int, str]) -> Union[int, str]:
    if isinstance(seed, bool):
        raise ValueError("seed must be an integer or string, not bool")
    if isinstance(seed, int):
        return seed
    if isinstance(seed, str):
        stripped = seed.strip()
        if not stripped:
            raise ValueError("seed string cannot be empty")
        if _INT_PATTERN.fullmatch(stripped):
            return int(stripped)
        return stripped
    raise ValueError(f"Unsupported seed type: {type(seed).__name__}")


def ensure_non_overlapping_ab_dirs(session_dir: Path, key_dir: Path) -> None:
    """Ensure SESSION and KEY are outside git repo (except out/) and do not overlap."""
    ensure_safe_output_dir(session_dir)
    ensure_safe_output_dir(key_dir)

    if session_dir.exists() and not session_dir.is_dir():
        raise ValueError(f"SESSION path exists and is not a directory: {session_dir}")
    if key_dir.exists() and not key_dir.is_dir():
        raise ValueError(f"KEY path exists and is not a directory: {key_dir}")

    s_res = _resolve_abs(session_dir)
    k_res = _resolve_abs(key_dir)

    if s_res == k_res:
        raise DatasetSecurityError(
            f"SESSION and KEY directories must not be the same directory: {s_res}"
        )
    if s_res in k_res.parents:
        raise DatasetSecurityError(
            f"KEY directory ({k_res}) must not be inside SESSION directory ({s_res})"
        )
    if k_res in s_res.parents:
        raise DatasetSecurityError(
            f"SESSION directory ({s_res}) must not be inside KEY directory ({k_res})"
        )

    if (session_dir / "unblind_key.json").exists():
        raise DatasetSecurityError(
            f"SESSION directory already contains unblind_key.json: {session_dir}"
        )
    if (key_dir / "index.html").exists() or (key_dir / "ballot.csv").exists():
        raise DatasetSecurityError(
            f"KEY directory appears to contain session files: {key_dir}"
        )


def wilson_interval_95(
    successes: int, total: int
) -> Tuple[Optional[float], Optional[float]]:
    """Compute two-sided 95% Wilson score confidence interval for k / n."""
    if total <= 0:
        return None, None
    if successes < 0 or successes > total:
        raise ValueError(f"Invalid counts for Wilson interval: {successes}/{total}")
    z = WILSON_Z_95
    z2 = z * z
    n = float(total)
    p = float(successes) / n
    denom = 1.0 + z2 / n
    center = (p + z2 / (2.0 * n)) / denom
    margin = (z * math.sqrt((p * (1.0 - p)) / n + z2 / (4.0 * n * n))) / denom
    low = max(0.0, center - margin)
    high = min(1.0, center + margin)
    return low, high


def _log_binom_pmf(i: int, n: int, p: float) -> float:
    return (
        math.lgamma(n + 1)
        - math.lgamma(i + 1)
        - math.lgamma(n - i + 1)
        + i * math.log(p)
        + (n - i) * math.log(1.0 - p)
    )


def two_sided_binomial_p_value(k: int, n: int, p: float = 0.5) -> Optional[float]:
    """Compute two-sided exact binomial test p-value (normal approx when n > 2000)."""
    if n <= 0:
        return None
    if k < 0 or k > n:
        raise ValueError(f"Invalid counts for binomial test: {k}/{n}")
    if p <= 0.0 or p >= 1.0:
        raise ValueError(f"Probability p must be in (0, 1), got {p}")

    if n > 2000:
        mean = n * p
        sd = math.sqrt(n * p * (1.0 - p))
        if sd == 0.0:
            return 1.0
        z = max(0.0, abs(k - mean) - 0.5) / sd
        return min(1.0, max(0.0, math.erfc(z / math.sqrt(2.0))))

    log_pk = _log_binom_pmf(k, n, p)
    tol = 1e-12
    total_p = 0.0
    for i in range(n + 1):
        lp = _log_binom_pmf(i, n, p)
        if lp <= log_pk + tol:
            total_p += math.exp(lp)
    return min(1.0, max(0.0, total_p))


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


def _render_index_html(pair_tokens: Sequence[str]) -> str:
    """Build a strictly offline, zero-leakage HTML evaluation UI for SESSION.

    Only opaque pair tokens are embedded; no version names, item IDs,
    original filenames, modes, scenarios, or external URLs may appear here.
    """
    tokens_json = json.dumps(list(pair_tokens), ensure_ascii=True)
    html_template = """<!DOCTYPE html>
<html lang="zh-Hant">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>ePhotoFrame 離線盲測評分工具</title>
<style>
:root {
  color-scheme: light dark;
  --bg: #f6f7f9;
  --card: #ffffff;
  --border: #d8dee6;
  --text: #1b2430;
  --muted: #5b6777;
  --accent: #0b63ce;
  --accent-soft: #e8f1fc;
  --danger: #b42318;
  --ok: #067647;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #11161d;
    --card: #1a212b;
    --border: #2c3747;
    --text: #e6edf3;
    --muted: #9aa7b8;
    --accent: #4c9aff;
    --accent-soft: #1a2e4a;
    --danger: #f97066;
    --ok: #47cd89;
  }
}
* { box-sizing: border-box; }
body {
  margin: 0;
  padding: 16px;
  font-family: -apple-system, BlinkMacSystemFont, "PingFang TC", "Helvetica Neue", sans-serif;
  background: var(--bg);
  color: var(--text);
  line-height: 1.45;
}
.wrap { max-width: 1320px; margin: 0 auto; }
.topbar {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
  align-items: center;
  justify-content: space-between;
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 12px 16px;
  margin-bottom: 14px;
}
.title-group h1 { font-size: 18px; margin: 0 0 2px 0; }
.sub { font-size: 13px; color: var(--muted); }
.actions { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
button, .file-btn {
  appearance: none;
  border: 1px solid var(--border);
  background: var(--card);
  color: var(--text);
  padding: 7px 12px;
  border-radius: 7px;
  font-size: 13px;
  cursor: pointer;
}
button:hover, .file-btn:hover { border-color: var(--accent); }
button.primary {
  background: var(--accent);
  color: #fff;
  border-color: var(--accent);
}
button.active {
  background: var(--accent-soft);
  border-color: var(--accent);
  color: var(--accent);
  font-weight: 600;
}
.nav-row {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
  align-items: center;
  justify-content: space-between;
  margin-bottom: 12px;
}
.token-pill {
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: 13px;
  padding: 4px 9px;
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: 6px;
}
.panels {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 12px;
  margin-bottom: 14px;
}
.panels.blink-mode {
  grid-template-columns: repeat(2, minmax(0, 1fr));
}
@media (max-width: 900px) {
  .panels, .panels.blink-mode { grid-template-columns: 1fr; }
}
.panel {
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 10px;
  display: flex;
  flex-direction: column;
  gap: 8px;
}
.panel-head {
  display: flex;
  justify-content: space-between;
  align-items: center;
  font-weight: 600;
  font-size: 14px;
}
.img-box {
  background: #0d1117;
  border-radius: 6px;
  min-height: 260px;
  display: flex;
  align-items: center;
  justify-content: center;
  overflow: hidden;
}
.img-box img {
  max-width: 100%;
  max-height: 62vh;
  object-fit: contain;
  display: block;
}
.controls {
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 14px 16px;
  display: grid;
  grid-template-columns: 1.2fr 1fr 1.2fr;
  gap: 16px;
}
@media (max-width: 960px) {
  .controls { grid-template-columns: 1fr; }
}
.ctrl-block h2 { font-size: 14px; margin: 0 0 8px 0; }
.btn-group { display: flex; flex-wrap: wrap; gap: 6px; }
.nat-row { display: flex; align-items: center; gap: 8px; margin-bottom: 8px; }
.nat-label { width: 58px; font-size: 13px; color: var(--muted); }
textarea {
  width: 100%;
  min-height: 68px;
  border-radius: 7px;
  border: 1px solid var(--border);
  background: var(--bg);
  color: var(--text);
  padding: 8px;
  font-family: inherit;
  font-size: 13px;
  resize: vertical;
}
.help-box {
  margin-top: 12px;
  font-size: 12px;
  color: var(--muted);
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 10px 14px;
}
.status-ok { color: var(--ok); font-weight: 600; }
.status-warn { color: var(--danger); }
.hidden { display: none !important; }
</style>
</head>
<body>
<div class="wrap">
  <div class="topbar">
    <div class="title-group">
      <h1>ePhotoFrame 修姿離線 A/B 盲測工具</h1>
      <div class="sub">純本機離線評分 · 左右已隨機調換 · 本目錄不含任何版本或原檔名資訊</div>
    </div>
    <div class="actions">
      <button type="button" id="toggle-view-btn">切換對比模式：並排</button>
      <button type="button" id="blink-orig-btn" class="hidden">按住顯示原圖</button>
      <label class="file-btn">匯入 ballot.csv<input type="file" id="import-csv" accept=".csv,text/csv" class="hidden"></label>
      <button type="button" id="copy-csv-btn">複製 CSV</button>
      <button type="button" id="export-csv-btn" class="primary">匯出 ballot.csv</button>
      <button type="button" id="reset-btn">清除暫存</button>
    </div>
  </div>

  <div class="nav-row">
    <div class="actions">
      <button type="button" id="prev-btn">上一題 (←)</button>
      <button type="button" id="next-btn">下一題 (→)</button>
      <button type="button" id="next-unscored-btn">跳至下一未評分</button>
      <select id="pair-select" aria-label="選擇配對"></select>
    </div>
    <div class="actions">
      <span id="progress-label" class="sub"></span>
      <span id="token-label" class="token-pill"></span>
    </div>
  </div>

  <div class="panels" id="panels-grid">
    <div class="panel" id="panel-orig">
      <div class="panel-head"><span>原圖 (Original)</span><span class="sub">對照基準</span></div>
      <div class="img-box"><img id="img-orig" alt="Original"></div>
    </div>
    <div class="panel" id="panel-left">
      <div class="panel-head"><span>左圖 (Left)</span><span id="left-badge" class="sub">候選</span></div>
      <div class="img-box"><img id="img-left" alt="Left candidate"></div>
    </div>
    <div class="panel" id="panel-right">
      <div class="panel-head"><span>右圖 (Right)</span><span id="right-badge" class="sub">候選</span></div>
      <div class="img-box"><img id="img-right" alt="Right candidate"></div>
    </div>
  </div>

  <div class="controls">
    <div class="ctrl-block">
      <h2>1. 勝出選擇 (choice)</h2>
      <div class="btn-group" id="choice-group">
        <button type="button" data-choice="left">左圖勝 (1)</button>
        <button type="button" data-choice="right">右圖勝 (2)</button>
        <button type="button" data-choice="tie">平手 tie (3)</button>
        <button type="button" data-choice="both_bad">皆不合格 both_bad (4)</button>
        <button type="button" data-choice="invalid">無效 invalid (5)</button>
      </div>
    </div>

    <div class="ctrl-block">
      <h2>2. 自然度評分 (1–5 分)</h2>
      <div class="nat-row">
        <span class="nat-label">左圖：</span>
        <div class="btn-group" id="nat-left-group">
          <button type="button" data-side="left" data-score="1">1</button>
          <button type="button" data-side="left" data-score="2">2</button>
          <button type="button" data-side="left" data-score="3">3</button>
          <button type="button" data-side="left" data-score="4">4</button>
          <button type="button" data-side="left" data-score="5">5</button>
        </div>
      </div>
      <div class="nat-row">
        <span class="nat-label">右圖：</span>
        <div class="btn-group" id="nat-right-group">
          <button type="button" data-side="right" data-score="1">1</button>
          <button type="button" data-side="right" data-score="2">2</button>
          <button type="button" data-side="right" data-score="3">3</button>
          <button type="button" data-side="right" data-score="4">4</button>
          <button type="button" data-side="right" data-score="5">5</button>
        </div>
      </div>
    </div>

    <div class="ctrl-block">
      <h2>3. 備註 (notes)</h2>
      <textarea id="notes-input" placeholder="記錄肢體比例、手部關節、背景變形、浮空或光影異常等觀察…"></textarea>
    </div>
  </div>

  <div class="help-box">
    自然度指標：1 = 嚴重解剖/背景失真或明顯不自然；2 = 明顯瑕疵；3 = 尚可但有輕微修圖痕跡；4 = 自然協調；5 = 完全自然無破綻。
    完成後請按「匯出 ballot.csv」並以 <code>pose_eval.py ab score</code> 搭配外部解盲金鑰進行解盲與統計。
    <span id="status-msg"></span>
  </div>
</div>

<script>
(function() {
  var TOKENS = __TOKENS_JSON__;
  var CHOICES = ["left", "right", "tie", "both_bad", "invalid"];
  var storageKey = "pose_eval_ab_" + (window.location.pathname || "") + "_" + (TOKENS.length ? TOKENS[0] : "empty");
  var currentIndex = 0;
  var blinkMode = false;
  var showingOriginal = false;
  var records = {};

  function emptyRec() {
    return { choice: "", naturalness_left: "", naturalness_right: "", notes: "" };
  }

  function loadState() {
    try {
      var raw = localStorage.getItem(storageKey);
      if (raw) {
        var parsed = JSON.parse(raw);
        if (parsed && typeof parsed === "object") {
          records = parsed;
        }
      }
    } catch (e) {}
    for (var i = 0; i < TOKENS.length; i++) {
      if (!records[TOKENS[i]]) {
        records[TOKENS[i]] = emptyRec();
      }
    }
  }

  function saveState() {
    try {
      localStorage.setItem(storageKey, JSON.stringify(records));
    } catch (e) {}
  }

  function isScored(tok) {
    var r = records[tok];
    return !!(r && r.choice);
  }

  function csvEscape(val) {
    var s = String(val == null ? "" : val);
    if (/[",\\r\\n]/.test(s)) {
      return '"' + s.replace(/"/g, '""') + '"';
    }
    return s;
  }

  function buildCsv() {
    var lines = ["pair_token,choice,naturalness_left,naturalness_right,notes"];
    for (var i = 0; i < TOKENS.length; i++) {
      var tok = TOKENS[i];
      var r = records[tok] || emptyRec();
      lines.push([
        csvEscape(tok),
        csvEscape(r.choice || ""),
        csvEscape(r.naturalness_left || ""),
        csvEscape(r.naturalness_right || ""),
        csvEscape(r.notes || "")
      ].join(","));
    }
    return lines.join("\\n") + "\\n";
  }

  function parseCsv(text) {
    var rows = [];
    var row = [];
    var cell = "";
    var inQuotes = false;
    for (var i = 0; i < text.length; i++) {
      var ch = text.charAt(i);
      if (inQuotes) {
        if (ch === '"') {
          if (i + 1 < text.length && text.charAt(i + 1) === '"') {
            cell += '"';
            i++;
          } else {
            inQuotes = false;
          }
        } else {
          cell += ch;
        }
      } else {
        if (ch === '"') {
          inQuotes = true;
        } else if (ch === ",") {
          row.push(cell);
          cell = "";
        } else if (ch === "\\n") {
          row.push(cell);
          rows.push(row);
          row = [];
          cell = "";
        } else if (ch !== "\\r") {
          cell += ch;
        }
      }
    }
    if (cell.length > 0 || row.length > 0) {
      row.push(cell);
      rows.push(row);
    }
    return rows;
  }

  function renderSelect() {
    var sel = document.getElementById("pair-select");
    sel.innerHTML = "";
    for (var i = 0; i < TOKENS.length; i++) {
      var tok = TOKENS[i];
      var opt = document.createElement("option");
      opt.value = String(i);
      opt.textContent = (i + 1) + "/" + TOKENS.length + " " + tok.slice(0, 8) + (isScored(tok) ? " [已評]" : " [未評]");
      if (i === currentIndex) opt.selected = true;
      sel.appendChild(opt);
    }
  }

  function render() {
    var msg = document.getElementById("status-msg");
    if (!TOKENS.length) {
      msg.textContent = "目前會話沒有任何配對。";
      return;
    }
    var tok = TOKENS[currentIndex];
    var rec = records[tok] || emptyRec();
    var scoredCount = 0;
    for (var i = 0; i < TOKENS.length; i++) {
      if (isScored(TOKENS[i])) scoredCount++;
    }
    document.getElementById("progress-label").textContent =
      "進度：" + (currentIndex + 1) + " / " + TOKENS.length + "（已完成 " + scoredCount + "）";
    document.getElementById("token-label").textContent = "Token: " + tok;

    var imgOrig = document.getElementById("img-orig");
    var imgLeft = document.getElementById("img-left");
    var imgRight = document.getElementById("img-right");
    imgOrig.src = "pairs/" + tok + "/orig.png";
    if (blinkMode && showingOriginal) {
      imgLeft.src = "pairs/" + tok + "/orig.png";
      imgRight.src = "pairs/" + tok + "/orig.png";
      document.getElementById("left-badge").textContent = "原圖對照中";
      document.getElementById("right-badge").textContent = "原圖對照中";
    } else {
      imgLeft.src = "pairs/" + tok + "/left.png";
      imgRight.src = "pairs/" + tok + "/right.png";
      document.getElementById("left-badge").textContent = "候選";
      document.getElementById("right-badge").textContent = "候選";
    }

    var grid = document.getElementById("panels-grid");
    var panelOrig = document.getElementById("panel-orig");
    var blinkBtn = document.getElementById("blink-orig-btn");
    var toggleBtn = document.getElementById("toggle-view-btn");
    if (blinkMode) {
      grid.classList.add("blink-mode");
      panelOrig.classList.add("hidden");
      blinkBtn.classList.remove("hidden");
      toggleBtn.textContent = "切換對比模式：閃爍";
    } else {
      grid.classList.remove("blink-mode");
      panelOrig.classList.remove("hidden");
      blinkBtn.classList.add("hidden");
      toggleBtn.textContent = "切換對比模式：並排";
    }

    var choiceBtns = document.querySelectorAll("#choice-group button");
    for (var j = 0; j < choiceBtns.length; j++) {
      var b = choiceBtns[j];
      b.classList.toggle("active", b.getAttribute("data-choice") === rec.choice);
    }
    var natBtns = document.querySelectorAll("#nat-left-group button, #nat-right-group button");
    for (var k = 0; k < natBtns.length; k++) {
      var nb = natBtns[k];
      var side = nb.getAttribute("data-side");
      var score = nb.getAttribute("data-score");
      var cur = side === "left" ? rec.naturalness_left : rec.naturalness_right;
      nb.classList.toggle("active", String(cur) === score);
    }
    document.getElementById("notes-input").value = rec.notes || "";
    renderSelect();
  }

  function setChoice(val) {
    if (!TOKENS.length) return;
    var tok = TOKENS[currentIndex];
    records[tok].choice = records[tok].choice === val ? "" : val;
    saveState();
    render();
  }

  function setNat(side, val) {
    if (!TOKENS.length) return;
    var tok = TOKENS[currentIndex];
    if (side === "left") {
      records[tok].naturalness_left = records[tok].naturalness_left === val ? "" : val;
    } else {
      records[tok].naturalness_right = records[tok].naturalness_right === val ? "" : val;
    }
    saveState();
    render();
  }

  document.getElementById("choice-group").addEventListener("click", function(ev) {
    var btn = ev.target.closest("button[data-choice]");
    if (btn) setChoice(btn.getAttribute("data-choice"));
  });
  document.getElementById("nat-left-group").addEventListener("click", function(ev) {
    var btn = ev.target.closest("button[data-score]");
    if (btn) setNat("left", btn.getAttribute("data-score"));
  });
  document.getElementById("nat-right-group").addEventListener("click", function(ev) {
    var btn = ev.target.closest("button[data-score]");
    if (btn) setNat("right", btn.getAttribute("data-score"));
  });
  document.getElementById("notes-input").addEventListener("input", function(ev) {
    if (!TOKENS.length) return;
    records[TOKENS[currentIndex]].notes = ev.target.value;
    saveState();
  });
  document.getElementById("prev-btn").addEventListener("click", function() {
    if (currentIndex > 0) { currentIndex--; render(); }
  });
  document.getElementById("next-btn").addEventListener("click", function() {
    if (currentIndex + 1 < TOKENS.length) { currentIndex++; render(); }
  });
  document.getElementById("next-unscored-btn").addEventListener("click", function() {
    for (var offset = 1; offset <= TOKENS.length; offset++) {
      var idx = (currentIndex + offset) % TOKENS.length;
      if (!isScored(TOKENS[idx])) {
        currentIndex = idx;
        render();
        return;
      }
    }
    document.getElementById("status-msg").textContent = "全部配對已完成評分！";
  });
  document.getElementById("pair-select").addEventListener("change", function(ev) {
    currentIndex = parseInt(ev.target.value, 10) || 0;
    render();
  });
  document.getElementById("toggle-view-btn").addEventListener("click", function() {
    blinkMode = !blinkMode;
    showingOriginal = false;
    render();
  });
  var blinkBtn = document.getElementById("blink-orig-btn");
  blinkBtn.addEventListener("mousedown", function() { showingOriginal = true; render(); });
  blinkBtn.addEventListener("mouseup", function() { showingOriginal = false; render(); });
  blinkBtn.addEventListener("mouseleave", function() { if (showingOriginal) { showingOriginal = false; render(); } });
  blinkBtn.addEventListener("touchstart", function(e) { e.preventDefault(); showingOriginal = true; render(); });
  blinkBtn.addEventListener("touchend", function() { showingOriginal = false; render(); });

  document.getElementById("export-csv-btn").addEventListener("click", function() {
    var blob = new Blob([buildCsv()], { type: "text/csv;charset=utf-8;" });
    var url = URL.createObjectURL(blob);
    var a = document.createElement("a");
    a.href = url;
    a.download = "ballot.csv";
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
    document.getElementById("status-msg").textContent = "已匯出 ballot.csv";
  });

  document.getElementById("copy-csv-btn").addEventListener("click", function() {
    var text = buildCsv();
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(function() {
        document.getElementById("status-msg").textContent = "已複製 CSV 至剪貼簿";
      });
    } else {
      var ta = document.createElement("textarea");
      ta.value = text;
      document.body.appendChild(ta);
      ta.select();
      document.execCommand("copy");
      document.body.removeChild(ta);
      document.getElementById("status-msg").textContent = "已複製 CSV";
    }
  });

  document.getElementById("import-csv").addEventListener("change", function(ev) {
    var file = ev.target.files && ev.target.files[0];
    if (!file) return;
    var reader = new FileReader();
    reader.onload = function(e) {
      var rows = parseCsv(String(e.target.result || "").replace(/^\\uFEFF/, ""));
      if (!rows.length) return;
      var header = rows[0].map(function(h) { return h.trim(); });
      var tokIdx = header.indexOf("pair_token");
      var chIdx = header.indexOf("choice");
      var nlIdx = header.indexOf("naturalness_left");
      var nrIdx = header.indexOf("naturalness_right");
      var ntIdx = header.indexOf("notes");
      if (tokIdx < 0 || chIdx < 0) return;
      var imported = 0;
      for (var r = 1; r < rows.length; r++) {
        var cols = rows[r];
        var tok = (cols[tokIdx] || "").trim();
        if (!records[tok]) continue;
        var ch = (cols[chIdx] || "").trim().toLowerCase();
        records[tok] = {
          choice: CHOICES.indexOf(ch) >= 0 ? ch : "",
          naturalness_left: nlIdx >= 0 ? (cols[nlIdx] || "").trim() : "",
          naturalness_right: nrIdx >= 0 ? (cols[nrIdx] || "").trim() : "",
          notes: ntIdx >= 0 ? (cols[ntIdx] || "") : ""
        };
        imported++;
      }
      saveState();
      render();
      document.getElementById("status-msg").textContent = "已匯入 " + imported + " 筆評分";
    };
    reader.readAsText(file, "utf-8");
    ev.target.value = "";
  });

  document.getElementById("reset-btn").addEventListener("click", function() {
    if (!confirm("確定清除本機瀏覽器內的評分暫存？")) return;
    localStorage.removeItem(storageKey);
    records = {};
    loadState();
    render();
    document.getElementById("status-msg").textContent = "已清除暫存";
  });

  document.addEventListener("keydown", function(ev) {
    var tag = (ev.target && ev.target.tagName) ? ev.target.tagName.toLowerCase() : "";
    if (tag === "textarea" || tag === "input" || tag === "select") return;
    if (ev.key === "1") setChoice("left");
    else if (ev.key === "2") setChoice("right");
    else if (ev.key === "3") setChoice("tie");
    else if (ev.key === "4") setChoice("both_bad");
    else if (ev.key === "5") setChoice("invalid");
    else if (ev.key === "ArrowLeft" && currentIndex > 0) { currentIndex--; render(); }
    else if (ev.key === "ArrowRight" && currentIndex + 1 < TOKENS.length) { currentIndex++; render(); }
  });

  loadState();
  render();
})();
</script>
</body>
</html>
"""
    return html_template.replace("__TOKENS_JSON__", tokens_json)


def _write_clean_png(path: Path, img: DecodedImage) -> None:
    """Re-encode decoded pixels to a fresh PNG with no ancillary metadata chunks."""
    encode_png(
        path=path,
        width=img.width,
        height=img.height,
        channels=img.channels,
        pixels=img.pixels,
        bit_depth=img.bit_depth,
        filter_type=0,
    )


def make_ab_session(
    dataset_dir: Path,
    baseline: str,
    candidate: str,
    session_dir: Path,
    key_dir: Path,
    seed: Optional[Union[int, str]] = None,
    allow_synthetic: bool = False,
    sips_bin: str = DEFAULT_SIPS_BIN,
    split: Optional[str] = None,
) -> Dict[str, Any]:
    """Build an anonymous randomized A/B blind-test session and separate unblind key."""
    if not isinstance(baseline, str) or not baseline.strip():
        raise ValueError("baseline version must be a non-empty string")
    if not isinstance(candidate, str) or not candidate.strip():
        raise ValueError("candidate version must be a non-empty string")
    baseline = baseline.strip()
    candidate = candidate.strip()
    if baseline == candidate:
        raise ValueError("baseline and candidate versions must be different")

    if seed is None:
        norm_seed: Union[int, str] = secrets.randbits(128)
        seed_source = "auto"
    else:
        norm_seed = _normalize_seed(seed)
        seed_source = "explicit"
    ensure_non_overlapping_ab_dirs(session_dir, key_dir)

    dataset = load_dataset(
        dataset_dir=dataset_dir,
        allow_synthetic=allow_synthetic,
        sips_bin=sips_bin,
        decode_images=True,
    )
    if dataset.unsafe_paths:
        raise DatasetSecurityError(
            f"Dataset contains forbidden unsafe paths: {dataset.unsafe_paths}"
        )
    if dataset.duplicate_ids:
        raise ValueError(
            f"Dataset contains duplicate item IDs: {sorted(set(dataset.duplicate_ids))}"
        )

    available_versions = {ver for it in dataset.items for ver in it.candidate_rels}
    if baseline not in available_versions:
        raise ValueError(f"Baseline version {baseline!r} not found in dataset candidates")
    if candidate not in available_versions:
        raise ValueError(f"Candidate version {candidate!r} not found in dataset candidates")

    eligible_items: List[LoadedItem] = []
    skipped_items: List[Dict[str, str]] = []

    for item in dataset.items:
        if split is not None and item.split != split:
            continue
        orig_p = item.original_path
        base_p = item.candidate_paths.get(baseline)
        cand_p = item.candidate_paths.get(candidate)

        skip_reason: Optional[str] = None
        if orig_p is None or orig_p not in dataset.decoded_images:
            skip_reason = dataset.decode_failures.get(orig_p, "missing_or_undecodable_original") if orig_p else "missing_original"
        elif base_p is None or base_p not in dataset.decoded_images:
            skip_reason = dataset.decode_failures.get(base_p, f"missing_or_undecodable_{baseline}") if base_p else f"missing_{baseline}"
        elif cand_p is None or cand_p not in dataset.decoded_images:
            skip_reason = dataset.decode_failures.get(cand_p, f"missing_or_undecodable_{candidate}") if cand_p else f"missing_{candidate}"

        if skip_reason is not None:
            skipped_items.append({"item_id": item.item_id, "reason": skip_reason})
            continue
        eligible_items.append(item)

    if not eligible_items:
        raise ValueError(
            "No eligible items with decoded original, baseline, and candidate images"
        )

    rng = random.Random(norm_seed)
    shuffled_items = list(eligible_items)
    rng.shuffle(shuffled_items)

    used_tokens = set()
    key_entries: List[KeyPairEntry] = []
    render_jobs: Dict[str, Tuple[DecodedImage, DecodedImage, DecodedImage]] = {}

    for order_idx, item in enumerate(shuffled_items):
        token = secrets.token_hex(10)
        while token in used_tokens:
            token = secrets.token_hex(10)
        used_tokens.add(token)

        swapped = bool(rng.getrandbits(1))
        if swapped:
            left_ver, right_ver = candidate, baseline
        else:
            left_ver, right_ver = baseline, candidate

        orig_img = dataset.decoded_images[item.original_path]  # type: ignore[index]
        left_img = dataset.decoded_images[item.candidate_paths[left_ver]]
        right_img = dataset.decoded_images[item.candidate_paths[right_ver]]

        key_entries.append(
            KeyPairEntry(
                pair_token=token,
                order_index=order_idx,
                item_id=item.item_id,
                left_version=left_ver,
                right_version=right_ver,
                swapped=swapped,
            )
        )
        render_jobs[token] = (orig_img, left_img, right_img)

    # Decouple SESSION presentation order from order_index so row position cannot leak swaps.
    session_order = sorted(used_tokens)

    # Materialize SESSION cleanly (no version names, item IDs, order_index, seed, or original filenames)
    pairs_root = session_dir / "pairs"
    if pairs_root.exists():
        shutil.rmtree(pairs_root)
    session_dir.mkdir(parents=True, exist_ok=True)
    pairs_root.mkdir(parents=True, exist_ok=True)

    for token in session_order:
        orig_img, left_img, right_img = render_jobs[token]
        pair_dir = pairs_root / token
        pair_dir.mkdir(parents=True, exist_ok=True)
        _write_clean_png(pair_dir / "orig.png", orig_img)
        _write_clean_png(pair_dir / "left.png", left_img)
        _write_clean_png(pair_dir / "right.png", right_img)

    ballot_path = session_dir / "ballot.csv"
    with ballot_path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh, lineterminator="\n")
        writer.writerow(list(BALLOT_COLUMNS))
        for token in session_order:
            writer.writerow([token, "", "", "", ""])

    index_path = session_dir / "index.html"
    index_path.write_text(_render_index_html(session_order), encoding="utf-8")

    # Materialize KEY separately (unblind_key.json ONLY in KEY)
    key_dir.mkdir(parents=True, exist_ok=True)
    left_cand_count = sum(1 for entry in key_entries if entry.swapped)
    left_base_count = len(key_entries) - left_cand_count

    key_payload = {
        "schema_version": AB_KEY_SCHEMA_VERSION,
        "baseline": baseline,
        "candidate": candidate,
        "seed": norm_seed,
        "seed_source": seed_source,
        "synthetic": dataset.synthetic,
        "split_filter": split,
        "total_pairs": len(key_entries),
        "left_is_candidate_count": left_cand_count,
        "left_is_baseline_count": left_base_count,
        "skipped_items": skipped_items,
        "pairs": [
            {
                "pair_token": e.pair_token,
                "order_index": e.order_index,
                "item_id": e.item_id,
                "left_version": e.left_version,
                "right_version": e.right_version,
                "swapped": e.swapped,
            }
            for e in key_entries
        ],
    }
    key_file = key_dir / "unblind_key.json"
    _write_json(key_file, key_payload)

    return {
        "session_dir": str(session_dir),
        "key_file": str(key_file),
        "ballot_csv": str(ballot_path),
        "index_html": str(index_path),
        "seed_source": seed_source,
        "seed_recorded_in": str(key_file),
        "synthetic": dataset.synthetic,
        "total_pairs": len(key_entries),
        "skipped_count": len(skipped_items),
        "left_is_candidate_count": left_cand_count,
        "left_is_baseline_count": left_base_count,
    }


def _parse_naturalness(raw: Optional[str], side: str) -> Tuple[Optional[int], Optional[str]]:
    if raw is None:
        return None, f"missing_naturalness_column_{side}"
    text = raw.strip()
    if not text:
        return None, None
    if not _INT_PATTERN.fullmatch(text):
        return None, f"invalid_naturalness_{side}"
    val = int(text)
    if val < MIN_NATURALNESS or val > MAX_NATURALNESS:
        return None, f"naturalness_out_of_range_{side}"
    return val, None


def _load_unblind_key(key_path: Path) -> Tuple[str, str, Dict[str, KeyPairEntry], Dict[str, Any]]:
    resolved_key = key_path / "unblind_key.json" if key_path.is_dir() else key_path
    if not resolved_key.is_file():
        raise FileNotFoundError(f"Unblind key file not found: {resolved_key}")

    try:
        raw = json.loads(resolved_key.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise ValueError(f"Invalid JSON in unblind key {resolved_key}: {exc}") from exc

    if not isinstance(raw, dict) or raw.get("schema_version") != AB_KEY_SCHEMA_VERSION:
        raise ValueError(
            f"Unsupported unblind key schema_version in {resolved_key}"
        )

    baseline = raw.get("baseline")
    candidate = raw.get("candidate")
    if not isinstance(baseline, str) or not baseline.strip():
        raise ValueError("Invalid baseline in unblind key")
    if not isinstance(candidate, str) or not candidate.strip():
        raise ValueError("Invalid candidate in unblind key")
    if baseline == candidate:
        raise ValueError("Key baseline and candidate versions must differ")

    raw_pairs = raw.get("pairs")
    if not isinstance(raw_pairs, list):
        raise ValueError("Unblind key 'pairs' must be a list")

    by_token: Dict[str, KeyPairEntry] = {}
    for idx, entry in enumerate(raw_pairs):
        if not isinstance(entry, dict):
            raise ValueError(f"Key pair entry [{idx}] must be an object")
        tok = entry.get("pair_token")
        item_id = entry.get("item_id")
        left_v = entry.get("left_version")
        right_v = entry.get("right_version")
        swapped = entry.get("swapped")
        order_index = entry.get("order_index", idx)
        if not isinstance(tok, str) or not tok.strip():
            raise ValueError(f"Key pair entry [{idx}] missing pair_token")
        if tok in by_token:
            raise ValueError(f"Duplicate pair_token in unblind key: {tok}")
        if not isinstance(item_id, str) or not item_id.strip():
            raise ValueError(f"Key pair entry [{idx}] missing item_id")
        if {left_v, right_v} != {baseline, candidate}:
            raise ValueError(
                f"Key pair {tok} versions ({left_v}, {right_v}) do not match ({baseline}, {candidate})"
            )
        if not isinstance(swapped, bool):
            swapped = left_v == candidate
        by_token[tok] = KeyPairEntry(
            pair_token=tok,
            order_index=int(order_index) if isinstance(order_index, int) else idx,
            item_id=item_id,
            left_version=left_v,
            right_version=right_v,
            swapped=swapped,
        )

    return baseline, candidate, by_token, raw


def _rate_with_ci(k: int, n: int) -> Tuple[Optional[float], List[Optional[float]]]:
    if n <= 0:
        return None, [None, None]
    lo, hi = wilson_interval_95(k, n)
    return k / float(n), [lo, hi]


def _summarize_version_stats(
    ballots: Sequence[EvaluatedBallot],
    version: str,
    baseline: str,
    candidate: str,
) -> Dict[str, Any]:
    n_total = len(ballots)
    wins = sum(1 for b in ballots if b.valid and b.winner_version == version)
    other_ver = candidate if version == baseline else baseline
    losses = sum(1 for b in ballots if b.valid and b.winner_version == other_ver)
    ties = sum(1 for b in ballots if b.valid and b.outcome == "tie")
    both_bad = sum(1 for b in ballots if b.valid and b.outcome == "both_bad")
    invalid = sum(1 for b in ballots if not b.valid)
    n_valid = n_total - invalid
    n_decided = wins + losses

    win_rate, win_ci = _rate_with_ci(wins, n_total)
    win_rate_valid, win_valid_ci = _rate_with_ci(wins, n_valid)
    win_rate_decisive, win_decisive_ci = _rate_with_ci(wins, n_decided)
    tie_rate, tie_ci = _rate_with_ci(ties, n_total)
    both_bad_rate, both_bad_ci = _rate_with_ci(both_bad, n_total)
    invalid_rate, invalid_ci = _rate_with_ci(invalid, n_total)

    nat_scores = [
        b.naturalness_by_version[version]
        for b in ballots
        if b.valid and version in b.naturalness_by_version
    ]
    nat_n = len(nat_scores)
    nat_mean: Optional[float] = (sum(nat_scores) / float(nat_n)) if nat_n else None
    nat_std: Optional[float] = None
    if nat_n > 1 and nat_mean is not None:
        var = sum((x - nat_mean) ** 2 for x in nat_scores) / float(nat_n - 1)
        nat_std = math.sqrt(var)

    return {
        "version": version,
        "n_total": n_total,
        "n_valid": n_valid,
        "n_decided": n_decided,
        "wins": wins,
        "losses": losses,
        "ties": ties,
        "both_bad": both_bad,
        "invalid": invalid,
        "win_rate": win_rate,
        "win_rate_ci95": win_ci,
        "win_rate_valid": win_rate_valid,
        "win_rate_valid_ci95": win_valid_ci,
        "win_rate_decisive": win_rate_decisive,
        "win_rate_decisive_ci95": win_decisive_ci,
        "tie_rate": tie_rate,
        "tie_rate_ci95": tie_ci,
        "both_bad_rate": both_bad_rate,
        "both_bad_rate_ci95": both_bad_ci,
        "invalid_rate": invalid_rate,
        "invalid_rate_ci95": invalid_ci,
        "naturalness_mean": nat_mean,
        "naturalness_std": nat_std,
        "naturalness_n": nat_n,
    }


def _summarize_pairwise_slice(
    ballots: Sequence[EvaluatedBallot],
    baseline: str,
    candidate: str,
) -> Dict[str, Any]:
    n_total = len(ballots)
    cand_wins = sum(1 for b in ballots if b.valid and b.winner_version == candidate)
    base_wins = sum(1 for b in ballots if b.valid and b.winner_version == baseline)
    ties = sum(1 for b in ballots if b.valid and b.outcome == "tie")
    both_bad = sum(1 for b in ballots if b.valid and b.outcome == "both_bad")
    invalid = sum(1 for b in ballots if not b.valid)
    n_valid = n_total - invalid
    n_decided = cand_wins + base_wins

    cand_rate, cand_ci = _rate_with_ci(cand_wins, n_total)
    base_rate, base_ci = _rate_with_ci(base_wins, n_total)
    tie_rate, tie_ci = _rate_with_ci(ties, n_total)
    both_bad_rate, both_bad_ci = _rate_with_ci(both_bad, n_total)
    invalid_rate, invalid_ci = _rate_with_ci(invalid, n_total)
    cand_dec_rate, cand_dec_ci = _rate_with_ci(cand_wins, n_decided)

    cand_nat = [
        b.naturalness_by_version[candidate]
        for b in ballots
        if b.valid and candidate in b.naturalness_by_version
    ]
    base_nat = [
        b.naturalness_by_version[baseline]
        for b in ballots
        if b.valid and baseline in b.naturalness_by_version
    ]

    return {
        "n_total": n_total,
        "n_valid": n_valid,
        "n_decided": n_decided,
        "candidate_wins": cand_wins,
        "baseline_wins": base_wins,
        "ties": ties,
        "both_bad": both_bad,
        "invalid": invalid,
        "candidate_win_rate": cand_rate,
        "candidate_win_rate_ci95": cand_ci,
        "baseline_win_rate": base_rate,
        "baseline_win_rate_ci95": base_ci,
        "candidate_win_rate_decisive": cand_dec_rate,
        "candidate_win_rate_decisive_ci95": cand_dec_ci,
        "tie_rate": tie_rate,
        "tie_rate_ci95": tie_ci,
        "both_bad_rate": both_bad_rate,
        "both_bad_rate_ci95": both_bad_ci,
        "invalid_rate": invalid_rate,
        "invalid_rate_ci95": invalid_ci,
        "candidate_naturalness_mean": (sum(cand_nat) / float(len(cand_nat))) if cand_nat else None,
        "candidate_naturalness_n": len(cand_nat),
        "baseline_naturalness_mean": (sum(base_nat) / float(len(base_nat))) if base_nat else None,
        "baseline_naturalness_n": len(base_nat),
    }


def _compute_position_bias(
    ballots: Sequence[EvaluatedBallot],
    baseline: str,
    candidate: str,
) -> Dict[str, Any]:
    known_ballots = [b for b in ballots if b.left_version is not None and b.right_version is not None]
    left_is_cand = sum(1 for b in known_ballots if b.left_version == candidate)
    left_is_base = sum(1 for b in known_ballots if b.left_version == baseline)

    valid_ballots = [b for b in ballots if b.valid]
    chose_left = sum(1 for b in valid_ballots if b.choice == "left")
    chose_right = sum(1 for b in valid_ballots if b.choice == "right")
    decided_side_n = chose_left + chose_right

    left_rate, left_ci = _rate_with_ci(chose_left, decided_side_n)
    right_rate, right_ci = _rate_with_ci(chose_right, decided_side_n)
    p_value = two_sided_binomial_p_value(chose_left, decided_side_n, 0.5)

    nat_left_vals = [b.naturalness_left for b in valid_ballots if b.naturalness_left is not None]
    nat_right_vals = [b.naturalness_right for b in valid_ballots if b.naturalness_right is not None]
    paired_diffs = [
        float(b.naturalness_left - b.naturalness_right)
        for b in valid_ballots
        if b.naturalness_left is not None and b.naturalness_right is not None
    ]

    nat_left_mean = (sum(nat_left_vals) / float(len(nat_left_vals))) if nat_left_vals else None
    nat_right_mean = (sum(nat_right_vals) / float(len(nat_right_vals))) if nat_right_vals else None
    nat_paired_diff = (sum(paired_diffs) / float(len(paired_diffs))) if paired_diffs else None

    # Compare candidate win rate by side assignment (among valid ballots where candidate side is known)
    cand_left_slice = [b for b in valid_ballots if b.left_version == candidate]
    cand_right_slice = [b for b in valid_ballots if b.right_version == candidate]
    cand_win_when_left = (
        sum(1 for b in cand_left_slice if b.winner_version == candidate) / float(len(cand_left_slice))
        if cand_left_slice
        else None
    )
    cand_win_when_right = (
        sum(1 for b in cand_right_slice if b.winner_version == candidate) / float(len(cand_right_slice))
        if cand_right_slice
        else None
    )

    bias_detected = False
    if decided_side_n >= 10 and p_value is not None and p_value < 0.05:
        bias_detected = True

    if decided_side_n < 10:
        note = "左右有效勝出樣本少於 10 筆，統計檢定檢定力不足，僅供參考。"
    elif bias_detected:
        dominant = "左側 (Left)" if chose_left > chose_right else "右側 (Right)"
        note = (
            f"偵測到顯著位置偏好（傾向選擇{dominant}，雙尾二項檢定 p={p_value:.4f} < 0.05），"
            "請檢查評測介面呈現、評分員習慣或樣本隨機平衡。"
        )
    else:
        note = f"未偵測到顯著左右位置偏好（雙尾二項檢定 p={p_value:.4f} >= 0.05）。"

    return {
        "left_is_candidate_count": left_is_cand,
        "left_is_baseline_count": left_is_base,
        "chose_left_count": chose_left,
        "chose_right_count": chose_right,
        "decided_side_n": decided_side_n,
        "left_choice_rate": left_rate,
        "left_choice_rate_ci95": left_ci,
        "right_choice_rate": right_rate,
        "right_choice_rate_ci95": right_ci,
        "binomial_p_value_two_sided": p_value,
        "naturalness_left_mean": nat_left_mean,
        "naturalness_left_n": len(nat_left_vals),
        "naturalness_right_mean": nat_right_mean,
        "naturalness_right_n": len(nat_right_vals),
        "naturalness_paired_diff_mean": nat_paired_diff,
        "naturalness_paired_diff_n": len(paired_diffs),
        "candidate_win_rate_when_left": cand_win_when_left,
        "candidate_win_rate_when_right": cand_win_when_right,
        "bias_detected": bias_detected,
        "note": note,
    }


def _fmt_num(val: Optional[float], digits: int = 4) -> str:
    if val is None or not math.isfinite(val):
        return "-"
    return f"{val:.{digits}f}"


def _fmt_ci(ci: Sequence[Optional[float]], digits: int = 3) -> str:
    if len(ci) != 2 or ci[0] is None or ci[1] is None:
        return "-"
    return f"[{ci[0]:.{digits}f}, {ci[1]:.{digits}f}]"


def _render_ab_report_md(report: Dict[str, Any]) -> str:
    baseline = report["baseline"]
    candidate = report["candidate"]
    ov = report["overall"]
    pb = report["position_bias"]
    comp = report["completeness"]

    lines: List[str] = [
        "# ePhotoFrame 修姿離線 A/B 盲測解盲統計報告",
        "",
        "> **重要聲明**：本報告統計離線盲測結果；**盲測工具跑通不等於真人自然度驗收**。"
        "唯有使用授權真實黃金集、足額代表性樣本、真人獨立盲測評分且無顯著位置偏好時，方可視為自然度驗收依據。",
        "",
    ]

    if report.get("synthetic"):
        lines.extend(
            [
                "> **注意：本資料集標記為合成資料（SYNTHETIC DATA），結果僅供工具流程驗證，嚴禁作真實模型驗收。**",
                "",
            ]
        )

    lines.extend(
        [
            f"- **比較版本**: baseline=`{baseline}` vs candidate=`{candidate}`",
            f"- **總投票筆數**: `{ov['n_total']}`（有效 `{ov['n_valid']}`，無效 `{ov['invalid']}`）",
            f"- **完整度**: key 預期 `{comp['expected_pairs']}` 對，實際配對 `{comp['matched_pairs']}` 對，缺漏 `{len(comp['missing_pair_tokens'])}` 對",
            "",
        ]
    )

    if report["warnings"]:
        lines.append("## 警告")
        for w in report["warnings"]:
            lines.append(f"- {w}")
        lines.append("")

    lines.append("## 整體版本統計（含 Wilson 95% 信賴區間與自然度）")
    lines.append(
        "| 版本 | N | 勝出 | 勝率 (95% CI) | 平手率 (95% CI) | 拒收率 both_bad (95% CI) | 無效率 (95% CI) | 自然度平均 (n) |"
    )
    lines.append("| --- | ---: | ---: | --- | --- | --- | --- | --- |")
    for ver in (baseline, candidate):
        vs = report["by_version"][ver]
        lines.append(
            f"| {ver} | {vs['n_total']} | {vs['wins']} | "
            f"{_fmt_num(vs['win_rate'], 3)} {_fmt_ci(vs['win_rate_ci95'])} | "
            f"{_fmt_num(vs['tie_rate'], 3)} {_fmt_ci(vs['tie_rate_ci95'])} | "
            f"{_fmt_num(vs['both_bad_rate'], 3)} {_fmt_ci(vs['both_bad_rate_ci95'])} | "
            f"{_fmt_num(vs['invalid_rate'], 3)} {_fmt_ci(vs['invalid_rate_ci95'])} | "
            f"{_fmt_num(vs['naturalness_mean'], 3)} ({vs['naturalness_n']}) |"
        )
    lines.append("")

    lines.append("## 左右位置偏好檢查")
    lines.extend(
        [
            f"- **呈現分佈**: 左=candidate `{pb['left_is_candidate_count']}` / 左=baseline `{pb['left_is_baseline_count']}`",
            f"- **有效左右勝出次數**: 左勝 `{pb['chose_left_count']}` ({_fmt_num(pb['left_choice_rate'], 3)} {_fmt_ci(pb['left_choice_rate_ci95'])}) vs 右勝 `{pb['chose_right_count']}` ({_fmt_num(pb['right_choice_rate'], 3)} {_fmt_ci(pb['right_choice_rate_ci95'])})",
            f"- **雙尾二項檢定 p-value**: `{_fmt_num(pb['binomial_p_value_two_sided'], 4)}`（偵測到偏好: `{pb['bias_detected']}`）",
            f"- **左右自然度平均**: 左 `{_fmt_num(pb['naturalness_left_mean'], 3)}` (n={pb['naturalness_left_n']}) vs 右 `{_fmt_num(pb['naturalness_right_mean'], 3)}` (n={pb['naturalness_right_n']})",
            f"- **Candidate 依側別勝率**: 在左時 `{_fmt_num(pb['candidate_win_rate_when_left'], 3)}` vs 在右時 `{_fmt_num(pb['candidate_win_rate_when_right'], 3)}`",
            f"- **判讀**: {pb['note']}",
            "",
        ]
    )

    lines.append("## 版本 × 模式 × 情境明細")
    lines.append(
        "| 版本 | 模式 | 情境 | N | 勝 | 平手 | both_bad | 無效 | 勝率 (95% CI) | 平手率 | 拒收率 | 無效率 | 自然度平均 (n) |"
    )
    lines.append(
        "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | --- |"
    )
    for row in report["by_version_mode_scenario"]:
        lines.append(
            f"| {row['version']} | {row['mode']} | {row['scenario']} | "
            f"{row['n_total']} | {row['wins']} | {row['ties']} | {row['both_bad']} | {row['invalid']} | "
            f"{_fmt_num(row['win_rate'], 3)} {_fmt_ci(row['win_rate_ci95'])} | "
            f"{_fmt_num(row['tie_rate'], 3)} | {_fmt_num(row['both_bad_rate'], 3)} | {_fmt_num(row['invalid_rate'], 3)} | "
            f"{_fmt_num(row['naturalness_mean'], 3)} ({row['naturalness_n']}) |"
        )
    lines.append("")

    inv = report["invalid_ballots"]
    if inv["count"] > 0:
        lines.append("## 無效 / 異常 Ballot 統計")
        for reason, cnt in sorted(inv["by_reason"].items()):
            lines.append(f"- `{reason}`: {cnt}")
        lines.append("")

    return "\n".join(lines) + "\n"


def score_ab_session(
    ballots_path: Path,
    key_path: Path,
    dataset_dir: Path,
    out_dir: Path,
    allow_synthetic: bool = False,
) -> Dict[str, Any]:
    """Unblind A/B ballot.csv using unblind_key.json and compute stratified statistics."""
    ensure_safe_output_dir(out_dir)

    resolved_ballots = (
        ballots_path / "ballot.csv" if ballots_path.is_dir() else ballots_path
    )
    if not resolved_ballots.is_file():
        raise FileNotFoundError(f"Ballot CSV file not found: {resolved_ballots}")

    baseline, candidate, key_by_token, key_raw = _load_unblind_key(key_path)

    dataset = load_dataset(
        dataset_dir=dataset_dir,
        allow_synthetic=allow_synthetic,
        decode_images=False,
    )
    if dataset.unsafe_paths:
        raise DatasetSecurityError(
            f"Dataset contains forbidden unsafe paths: {dataset.unsafe_paths}"
        )
    if dataset.duplicate_ids:
        raise ValueError(
            f"Dataset contains duplicate item IDs: {sorted(set(dataset.duplicate_ids))}"
        )

    item_by_id: Dict[str, LoadedItem] = {it.item_id: it for it in dataset.items}
    for entry in key_by_token.values():
        if entry.item_id not in item_by_id:
            raise ValueError(
                f"Unblind key references item_id {entry.item_id!r} not present in dataset"
            )

    with resolved_ballots.open("r", encoding="utf-8-sig", newline="") as fh:
        reader = csv.DictReader(fh)
        if not reader.fieldnames:
            raise ValueError(f"Ballot CSV has no header row: {resolved_ballots}")
        required_cols = {"pair_token", "choice", "naturalness_left", "naturalness_right"}
        missing_cols = sorted(required_cols - set(reader.fieldnames))
        if missing_cols:
            raise ValueError(
                f"Ballot CSV missing required columns {missing_cols}: {resolved_ballots}"
            )
        raw_rows = list(reader)

    token_freq: Dict[str, int] = {}
    for row in raw_rows:
        tok = (row.get("pair_token") or "").strip()
        if tok:
            token_freq[tok] = token_freq.get(tok, 0) + 1

    evaluated: List[EvaluatedBallot] = []
    seen_known_tokens = set()

    for idx, row in enumerate(raw_rows):
        row_num = idx + 2  # 1-based CSV line number including header
        invalid_reasons: List[str] = []

        if None in row:
            invalid_reasons.append("malformed_csv_extra_columns")
        if any(row.get(col) is None for col in required_cols):
            invalid_reasons.append("malformed_csv_missing_columns")

        tok = (row.get("pair_token") or "").strip()
        raw_choice = (row.get("choice") or "").strip()
        choice_norm = raw_choice.lower()
        notes = (row.get("notes") or "").strip()

        if not tok:
            invalid_reasons.append("empty_pair_token")
        elif token_freq.get(tok, 0) > 1:
            invalid_reasons.append("duplicate_pair_token")

        key_entry = key_by_token.get(tok) if tok else None
        if tok and key_entry is None:
            invalid_reasons.append("unknown_token")
        elif key_entry is not None:
            seen_known_tokens.add(tok)

        if choice_norm not in VALID_CHOICES:
            invalid_reasons.append("invalid_choice")
        elif choice_norm == "invalid":
            invalid_reasons.append("explicit_invalid")

        nat_left, nl_err = _parse_naturalness(row.get("naturalness_left"), "left")
        nat_right, nr_err = _parse_naturalness(row.get("naturalness_right"), "right")
        if nl_err:
            invalid_reasons.append(nl_err)
        if nr_err:
            invalid_reasons.append(nr_err)

        item_id: Optional[str] = None
        mode = "<unknown>"
        scenarios = ["<unknown>"]
        left_ver: Optional[str] = None
        right_ver: Optional[str] = None
        swapped: Optional[bool] = None

        if key_entry is not None:
            item_id = key_entry.item_id
            left_ver = key_entry.left_version
            right_ver = key_entry.right_version
            swapped = key_entry.swapped
            item = item_by_id[item_id]
            mode = item.mode or "<unknown>"
            scenarios = list(item.scenarios) if item.scenarios else ["<unknown>"]

        is_valid = len(invalid_reasons) == 0
        if not is_valid:
            evaluated.append(
                EvaluatedBallot(
                    row_index=row_num,
                    pair_token=tok,
                    raw_choice=raw_choice,
                    choice=None,
                    valid=False,
                    invalid_reasons=invalid_reasons,
                    item_id=item_id,
                    mode=mode,
                    scenarios=scenarios,
                    left_version=left_ver,
                    right_version=right_ver,
                    swapped=swapped,
                    outcome="invalid",
                    winner_version=None,
                    naturalness_left=None,
                    naturalness_right=None,
                    naturalness_by_version={},
                    notes=notes,
                )
            )
            continue

        assert key_entry is not None and left_ver is not None and right_ver is not None
        winner_ver: Optional[str] = None
        if choice_norm == "left":
            winner_ver = left_ver
            outcome = "candidate_win" if winner_ver == candidate else "baseline_win"
        elif choice_norm == "right":
            winner_ver = right_ver
            outcome = "candidate_win" if winner_ver == candidate else "baseline_win"
        elif choice_norm == "tie":
            outcome = "tie"
        else:
            outcome = "both_bad"

        nat_by_ver: Dict[str, int] = {}
        if nat_left is not None:
            nat_by_ver[left_ver] = nat_left
        if nat_right is not None:
            nat_by_ver[right_ver] = nat_right

        evaluated.append(
            EvaluatedBallot(
                row_index=row_num,
                pair_token=tok,
                raw_choice=raw_choice,
                choice=choice_norm,
                valid=True,
                invalid_reasons=[],
                item_id=item_id,
                mode=mode,
                scenarios=scenarios,
                left_version=left_ver,
                right_version=right_ver,
                swapped=swapped,
                outcome=outcome,
                winner_version=winner_ver,
                naturalness_left=nat_left,
                naturalness_right=nat_right,
                naturalness_by_version=nat_by_ver,
                notes=notes,
            )
        )

    overall_pairwise = _summarize_pairwise_slice(evaluated, baseline, candidate)
    by_version = {
        ver: _summarize_version_stats(evaluated, ver, baseline, candidate)
        for ver in (baseline, candidate)
    }

    by_mode_groups: Dict[str, List[EvaluatedBallot]] = {}
    by_ms_groups: Dict[Tuple[str, str], List[EvaluatedBallot]] = {}
    for b in evaluated:
        by_mode_groups.setdefault(b.mode, []).append(b)
        for sc in b.scenarios:
            by_ms_groups.setdefault((b.mode, sc), []).append(b)

    by_version_mode: List[Dict[str, Any]] = []
    pairwise_by_mode: List[Dict[str, Any]] = []
    for mode_key in sorted(by_mode_groups.keys()):
        grp = by_mode_groups[mode_key]
        pw = _summarize_pairwise_slice(grp, baseline, candidate)
        pw["mode"] = mode_key
        pairwise_by_mode.append(pw)
        for ver in (baseline, candidate):
            vs = _summarize_version_stats(grp, ver, baseline, candidate)
            vs["mode"] = mode_key
            by_version_mode.append(vs)

    by_version_mode_scenario: List[Dict[str, Any]] = []
    pairwise_by_mode_scenario: List[Dict[str, Any]] = []
    for mode_key, sc_key in sorted(by_ms_groups.keys()):
        grp = by_ms_groups[(mode_key, sc_key)]
        pw = _summarize_pairwise_slice(grp, baseline, candidate)
        pw["mode"] = mode_key
        pw["scenario"] = sc_key
        pairwise_by_mode_scenario.append(pw)
        for ver in (baseline, candidate):
            vs = _summarize_version_stats(grp, ver, baseline, candidate)
            vs["mode"] = mode_key
            vs["scenario"] = sc_key
            by_version_mode_scenario.append(vs)

    position_bias = _compute_position_bias(evaluated, baseline, candidate)

    missing_tokens = sorted(set(key_by_token.keys()) - seen_known_tokens)
    invalid_rows = [b for b in evaluated if not b.valid]
    reason_counts: Dict[str, int] = {}
    for b in invalid_rows:
        for r in b.invalid_reasons:
            reason_counts[r] = reason_counts.get(r, 0) + 1

    warnings: List[str] = []
    if dataset.synthetic:
        warnings.append("synthetic_dataset_not_for_real_acceptance")
    if missing_tokens:
        warnings.append(
            f"missing_ballots_for_{len(missing_tokens)}_key_pairs"
        )
    if position_bias["bias_detected"]:
        warnings.append("left_right_position_bias_detected")
    if overall_pairwise["invalid"] > 0:
        warnings.append(f"invalid_ballots_detected:{overall_pairwise['invalid']}")
    if key_raw.get("seed") is not None and not raw_rows:
        warnings.append("ballot_csv_has_no_rows")

    report: Dict[str, Any] = {
        "schema_version": AB_REPORT_SCHEMA_VERSION,
        "synthetic": dataset.synthetic,
        "not_for_real_acceptance_alone": True,
        "acceptance_note": (
            "Passing A/B blind-test tooling does not constitute real-user naturalness acceptance."
        ),
        "baseline": baseline,
        "candidate": candidate,
        "seed": key_raw.get("seed"),
        "warnings": warnings,
        "overall": overall_pairwise,
        "by_version": by_version,
        "by_version_mode": by_version_mode,
        "by_version_mode_scenario": by_version_mode_scenario,
        "pairwise_by_mode": pairwise_by_mode,
        "pairwise_by_mode_scenario": pairwise_by_mode_scenario,
        "position_bias": position_bias,
        "completeness": {
            "expected_pairs": len(key_by_token),
            "ballot_rows_total": len(evaluated),
            "matched_pairs": len(seen_known_tokens),
            "missing_pair_tokens": missing_tokens,
            "coverage_complete": len(missing_tokens) == 0,
        },
        "invalid_ballots": {
            "count": len(invalid_rows),
            "by_reason": dict(sorted(reason_counts.items())),
            "rows": [
                {
                    "row_index": b.row_index,
                    "pair_token": b.pair_token,
                    "raw_choice": b.raw_choice,
                    "reasons": b.invalid_reasons,
                }
                for b in invalid_rows
            ],
        },
        "unblinded_rows": [
            {
                "row_index": b.row_index,
                "pair_token": b.pair_token,
                "item_id": b.item_id,
                "mode": b.mode,
                "scenarios": b.scenarios,
                "left_version": b.left_version,
                "right_version": b.right_version,
                "choice": b.choice,
                "raw_choice": b.raw_choice,
                "valid": b.valid,
                "invalid_reasons": b.invalid_reasons,
                "outcome": b.outcome,
                "winner_version": b.winner_version,
                "naturalness_left": b.naturalness_left,
                "naturalness_right": b.naturalness_right,
                "naturalness_by_version": b.naturalness_by_version,
                "notes": b.notes,
            }
            for b in evaluated
        ],
    }

    out_dir.mkdir(parents=True, exist_ok=True)
    report_json_path = out_dir / "ab_report.json"
    report_md_path = out_dir / "ab_report.md"
    _write_json(report_json_path, report)
    report_md_path.write_text(_render_ab_report_md(report), encoding="utf-8")

    return report
