# ePhotoFrame 修姿離線驗收工具指南

本文件說明 ePhotoFrame 新三檔修姿模式（**矯正體態 `posture_correct`**、**優化擺姿 `pose_optimize`**、**智能美姿 `smart_beauty`**）的獨立離線驗收工具，位於 `scripts/pose_eval/`。

本工具只依賴 macOS 系統 Python 3（相容 Python 3.9+）標準庫及本機 `/usr/bin/sips`，不需伺服器、不聯網、不上傳相片、不依賴 App / Xcode / 外部套件或模型權重，可與 App 本體開發完全並行。

> **目前階段範圍**：本文件對應 `[1/2]` 驗收階段（黃金集驗證、真實計算指標、一票否決門檻及基準與候選離線批量比較）。匿名隨機 A/B 盲測與人工自然度評分統計將由後續 `[2/2]` 子任務補上。

---

## 1. 外部資料目錄結構

黃金集原圖、候選圖、遮罩與外部 embedding JSON **必須存放在 git repo 之外的本機獨立目錄**（例如自訂外部目錄 `external_pose_eval_data/`）。若資料目錄位於任何 git repo 內，工具會直接拒絕執行（除非是由 `synth` 產生的合成資料並明確加上 `--allow-synthetic`）。

建議的外部資料目錄結構（示意僅使用相對路徑）：

```text
external_pose_eval_data/
├── manifest.json
├── config.json
├── images/
│   ├── item_0001_orig.png
│   ├── item_0001_v1.png
│   ├── item_0001_v2.png
│   └── ...
├── masks/
│   └── item_0001_mask.png
└── embeddings/
    ├── item_0001_orig_face.json
    └── ...
```

- 支援格式：非交錯 8-bit / 16-bit PNG（灰階、灰階+Alpha、RGB、RGBA，完整支援全部 5 種 PNG filter，16-bit 自動正規化至 `0–1`）。調色盤 PNG（`color_type=3`）與交錯 PNG 會直接判為 `invalid`。
- 非 PNG 影像（如 JPEG / HEIC）會透過 `/usr/bin/sips -s format png` 轉換至系統暫存目錄後再解碼；若缺少 `sips` 或轉換失敗，該項目一律判為 `invalid`，絕不當作通過。

---

## 2. Schema 示例（僅相對路徑與假資料）

### 2.1 `manifest.json`（`pose_eval/v1`）

- 禁止出現任何絕對路徑（如 `/Users/...`、`~/`）或上層路徑（`..`）。
- 固定模式詞表：`posture_correct`、`pose_optimize`、`smart_beauty`。
- 固定分組詞表：`calib`、`test`。
- 固定情境詞表（14 項）：`frontal`、`profile`、`sitting`、`standing`、`leaning`、`holding_object`、`geometric_background`、`striped_clothing`、`harsh_side_light`、`wide_angle`、`multi_person`、`occlusion`、`small_face`、`expected_skip`。
- 固定否決欄位（6 項）：`finger_joints`、`proportion_floating`、`object_integrity`、`lighting_shadow`、`composition_background`、`micro_expression`，值只可為 `pass`、`fail`、`unknown`，並須附來源 `human` 或 `vlm:<model>`。

```json
{
  "schema_version": "pose_eval/v1",
  "synthetic": true,
  "items": [
    {
      "id": "demo_0001",
      "subject_group": "anon_group_001",
      "split": "test",
      "mode": "posture_correct",
      "scenarios": ["frontal", "standing"],
      "license": {
        "source": "synthetic-or-authorized-source-id",
        "consent": true,
        "license_id": "LIC-DEMO-001"
      },
      "original": "images/demo_0001_orig.png",
      "candidates": {
        "v1": "images/demo_0001_v1.png",
        "v2": "images/demo_0001_v2.png"
      },
      "preserve_mask": "masks/demo_0001_mask.png",
      "keypoints": {
        "original": {
          "body": [[32.0, 14.0, 2], "... 共 17 個 COCO-17 [x, y, v] 點 ..."]
        },
        "target": {
          "body": [[32.0, 13.0, 2], "... 共 17 個 COCO-17 [x, y, v] 點 ..."]
        },
        "candidates": {
          "v1": {
            "body": [[32.0, 13.5, 2], "..."],
            "left_hand": ["可選：21 個手部 [x, y, v] 點"],
            "right_hand": ["可選：21 個手部 [x, y, v] 點"]
          },
          "v2": {
            "body": [[32.0, 13.1, 2], "..."]
          }
        }
      },
      "support_points": {
        "original": {
          "left_foot": [27.0, 54.0],
          "right_foot": [37.0, 54.0]
        },
        "candidates": {
          "v1": {
            "left_foot": [27.0, 54.0],
            "right_foot": [37.0, 54.0]
          },
          "v2": {
            "left_foot": [27.0, 54.0],
            "right_foot": [37.0, 54.0]
          }
        }
      },
      "embeddings": {
        "original": {
          "face": "embeddings/demo_0001_orig_face.json",
          "clothing": {
            "model": "synthetic-random-v0",
            "dim": 4,
            "vector": [0.5, 0.5, 0.5, 0.5]
          }
        },
        "candidates": {
          "v1": {
            "face": {
              "model": "synthetic-random-v0",
              "dim": 4,
              "vector": [0.51, 0.49, 0.5, 0.5]
            },
            "clothing": {
              "model": "synthetic-random-v0",
              "dim": 4,
              "vector": [0.5, 0.5, 0.5, 0.5]
            }
          },
          "v2": {
            "face": {
              "model": "synthetic-random-v0",
              "dim": 4,
              "vector": [0.5, 0.5, 0.5, 0.5]
            },
            "clothing": {
              "model": "synthetic-random-v0",
              "dim": 4,
              "vector": [0.5, 0.5, 0.5, 0.5]
            }
          }
        }
      },
      "veto": {
        "v1": {
          "source": "human",
          "finger_joints": "pass",
          "proportion_floating": "pass",
          "object_integrity": "pass",
          "lighting_shadow": "pass",
          "composition_background": "pass",
          "micro_expression": "pass"
        },
        "v2": {
          "source": "vlm:external-vlm-id",
          "finger_joints": "pass",
          "proportion_floating": "pass",
          "object_integrity": "pass",
          "lighting_shadow": "pass",
          "composition_background": "pass",
          "micro_expression": "pass"
        }
      }
    }
  ]
}
```

### 2.2 `config.json`（`pose_eval_config/v1`）

- 預設所有門檻的 `value` 皆為 `null`、`calibrated` 為 `false`、`calibration_ref` 為 `null`。
- **嚴禁把未經校準的 `0.7` 當作通用門檻預設值**：只要門檻為 `null` 即視為未設定，項目一律不通過。
- 每個模式必須各自設定 `required_metrics` 與門檻，且**嚴禁全圖只用像素指標（例如只列 `bg_psnr`）**。

```json
{
  "schema_version": "pose_eval_config/v1",
  "models": {
    "face_embedding": { "name": "unset", "version": "0" },
    "clothing_embedding": { "name": "unset", "version": "0" },
    "pose_annotator": { "name": "unset", "version": "0" },
    "vlm": { "name": "unset", "version": "0" },
    "candidate_generators": {
      "v1": { "name": "baseline-generator", "version": "1.0" },
      "v2": { "name": "candidate-generator", "version": "2.0" }
    }
  },
  "evaluation": {
    "pck_alpha": 0.2,
    "min_mask_pixels": 16,
    "ahash_max_hamming": 4,
    "color_only": {
      "min_raw_diff": 0.03,
      "max_norm_residual": 0.15,
      "max_pose_delta": 0.01
    }
  },
  "acceptance": {
    "min_test_items": 100,
    "max_test_items_warn": 300,
    "min_scenario_counts": {
      "frontal": 5,
      "profile": 5,
      "sitting": 5,
      "standing": 5,
      "leaning": 5,
      "holding_object": 5,
      "geometric_background": 5,
      "striped_clothing": 5,
      "harsh_side_light": 5,
      "wide_angle": 5,
      "multi_person": 5,
      "occlusion": 5,
      "small_face": 5,
      "expected_skip": 5
    }
  },
  "modes": {
    "posture_correct": {
      "required_metrics": [
        "bg_psnr",
        "face_cosine",
        "clothing_cosine",
        "pose_pck_improvement",
        "pose_oks_improvement",
        "support_drift"
      ],
      "thresholds": {
        "bg_psnr_min": { "value": null, "calibrated": false, "calibration_ref": null },
        "face_cosine_min": { "value": null, "calibrated": false, "calibration_ref": null },
        "clothing_cosine_min": { "value": null, "calibrated": false, "calibration_ref": null },
        "pose_pck_improvement_min": { "value": null, "calibrated": false, "calibration_ref": null },
        "pose_oks_improvement_min": { "value": null, "calibrated": false, "calibration_ref": null },
        "support_drift_max": { "value": null, "calibrated": false, "calibration_ref": null }
      },
      "ranking_weights": {
        "bg_psnr": 0.15,
        "face_cosine": 0.25,
        "clothing_cosine": 0.15,
        "pose_pck_improvement": 0.20,
        "pose_oks_improvement": 0.15,
        "support_drift": -0.10
      },
      "ranking_scales": {
        "bg_psnr": 100.0
      }
    },
    "pose_optimize": { "... 同結構按模式校準門檻 ..." },
    "smart_beauty": { "... 同結構按模式校準門檻 ..." }
  }
}
```

---

## 3. 逐步執行命令

### 步驟 A：產生可重現合成資料（無真臉、幾何圖形與火柴人）

```bash
TMP_SYNTH=$(mktemp -d)
python3 scripts/pose_eval/pose_eval.py synth --out "$TMP_SYNTH/ds" --n 24 --seed 42
```

### 步驟 B：建立全 `null` 預設設定範本（用於校準前準備）

```bash
python3 scripts/pose_eval/pose_eval.py init-config --out "$TMP_SYNTH/config_template.json"
```

### 步驟 C：驗證資料集完整性、洩漏、缺失標註與情境覆蓋

```bash
python3 scripts/pose_eval/pose_eval.py validate \
  --dataset "$TMP_SYNTH/ds" \
  --config "$TMP_SYNTH/ds/config.json"
```

### 步驟 D：離線批量比較 Baseline 與 Candidate（輸出 `report.json` 與 `report.md`）

> 輸出目錄 `--out` 若位於 git repo 內，除非放在受 `.gitignore` 忽略的 `scripts/pose_eval/out/`，否則一律會被拒絕。建議輸出至 repo 外的暫存目錄或 `scripts/pose_eval/out/<run_name>`。

```bash
python3 scripts/pose_eval/pose_eval.py compare \
  --dataset "$TMP_SYNTH/ds" \
  --config "$TMP_SYNTH/ds/config.json" \
  --baseline v1 \
  --candidate v2 \
  --out "$TMP_SYNTH/out"
```

### 步驟 E：執行單元測試（Python 3.14 / macOS `/usr/bin/python3` 3.9）

```bash
python3 -m unittest discover -s scripts/pose_eval/tests -t scripts/pose_eval -v
/usr/bin/python3 -m unittest discover -s scripts/pose_eval/tests -t scripts/pose_eval -v
```

### Exit Code 定義

- `0`：`ACCEPTED`（或 `synth`／`init-config` 成功完成）。
- `1`：輸入錯誤、Schema 錯誤或安全邊界拒絕（例如資料目錄在 git repo 內、出現絕對路徑或 `..`、輸出目錄在未忽略的 repo 路徑）。
- `3`：驗證或比較已執行並完成報表，但狀態為 **未驗收 `NOT_ACCEPTED`**（例如 `test` 少於 100 項、門檻未校準、缺失標註、偵測到資料洩漏、情境覆蓋不足或合成資料）。

---

## 4. 各指標意義與外部依賴邊界

| 指標 / 欄位 | 計算定義 | 需要外部模型或人工標註？ | 邊界與誤用警告 |
| --- | --- | --- | --- |
| `bg_psnr` | 僅在 `preserve_mask`（非人物、非遮擋背景）像素計算 PSNR；像素完全相同記為上限 `100.0` dB；尺寸不符、無法解碼或遮罩像素低於下限計為 `invalid`。 | 需要外部提供精確的 `preserve_mask`。 | **PSNR 不是 LPIPS，亦不能代表人類感知品質或真實美學表現**；只用來檢查背景是否被意外改動，絕不可全圖只測像素。 |
| `face_cosine` / `clothing_cosine` | 要求原相與候選必須具備相同的 `model` 名稱與 `dim` 維度，計算餘弦相似度；缺失、維度不符、模型不符、`NaN`/`Inf` 或零向量均計 `invalid`。 | **是**：必須由外部真實人臉／衣著特徵模型預先萃取並寫入向量。 | 合成產生器的 `synthetic-random-v0` 只是隨機單位向量佔位符，**絕對不是 ArcFace 或真實身份保護模型**。 |
| `pose_pck_improvement` / `pose_oks_improvement` | 以目標姿勢（`target`）軀幹尺度正規化計算 PCK@α，並依 COCO-17 各關節 sigma 計算 OKS；分別對原相及候選對目標評分，改善量 = `候選 − 原相`。可另附 21 點手部關節座標。 | **是**：必須由外部人工或外部姿態標註器提供原相、各候選與目標 COCO-17 關節座標。 | 對於 `expected_skip` 項目，若候選維持與原相完全一致，不要求正向姿勢改善量；但一旦被改動即一票否決。 |
| `support_drift` | 計算原相與候選對應支撐點（如左右腳、坐墊、扶手接觸點）的最大位移，並以人物高度正規化。 | **是**：依賴外部提供原相與候選支撐點座標。 | 用於捕捉浮空、腳底滑移等物理不合理現象。 |
| `color_only` | 在人物區域（`preserve_mask` 以外）檢查：若原始像素差異大，但逐通道減均值除標準差正規化後殘差很小，且姿勢改善量 `≈ 0`，則標記為 `color_only` 並直接拒收。 | 依賴正確的 `preserve_mask` 與姿勢關鍵點。 | 防止僅套用調色／濾鏡而未實質修姿的模型混過評估。 |
| `veto`（6 欄一票否決） | `finger_joints`、`proportion_floating`、`object_integrity`、`lighting_shadow`、`composition_background`、`micro_expression`，僅接受 `pass` / `fail` / `unknown` 並附 `human` 或 `vlm:<model>`。 | **是**：完全依賴外部人工審核或外部 VLM 審核結果。 | 任何欄位為 `fail`、`unknown` 或缺失皆直接拒收；本離線工具不呼叫 VLM API。 |

---

## 5. 私隱、授權與防外洩規則

1. **禁止收集未授權私人相片**：每筆資料必須具備 `license.source`、`license.consent: true` 及 `license.license_id`。
2. **嚴禁把圖檔、向量或私人路徑寫入 Git**：
   - `scripts/pose_eval/.gitignore` 已忽略 `data/`、`out/`、`*.png`、`*.jpg`、`*.jpeg`、`*.heic`、`*.npy`、`embeddings*`。
   - manifest 內只允許相對路徑，出現 `/` 開頭、`~/`、磁碟機代號、反斜線或 `..` 會立即被拒絕。
3. **禁止小樣本複製湊數與跨組外洩**：
   - 同一 `subject_group` 同時出現在 `calib` 與 `test` 會判為跨組資料洩漏（`cross_split_subject_group_leakage`）。
   - 不同項目之間只要檔案 `sha256` 相同即判為重複資料洩漏（`duplicate_sha256_leakage`）。
   - 解碼後 8×8 `aHash` 漢明距離過近的不同檔案會列出近重複警告。

---

## 6. 驗收判定與一票否決排名規則

### 一票否決先於排名

對於每個 `(item, version)` 評估對象，以下任何一項成立即**直接拒收**（不參與通過項目排名）：
- 任何圖片解碼失敗、尺寸錯位、遮罩為空或低於下限、向量缺失／維度錯／模型錯／`NaN`／`Inf`／零向量（`invalid`）
- 任何必要標註或門檻缺失（`missing` 或門檻為 `null`）
- 6 項 `veto` 任意一欄為 `fail` 或 `unknown`
- 觸發 `color_only`
- `bg_psnr`、`face_cosine`、`clothing_cosine`、`pose_pck_improvement`、`pose_oks_improvement`、`support_drift` 任一不達所屬模式門檻
- `expected_skip` 項目遭到修改（`expected_skip_modified`）

只有**全部通過一票否決**的項目，才會依據 `config.json` 中各模式可設定的 `ranking_weights` 計算加權分數並進行排名與成對勝負統計。

### `ACCEPTED` 與 `未驗收 NOT_ACCEPTED` 條件

必須**同時**滿足下列全部條件，報告頂部才會標示 `ACCEPTED`（exit code `0`）；否則一律標示 `未驗收 NOT_ACCEPTED`（exit code `3`）並列出所有原因：
1. 非合成資料（`synthetic` 必須為 `false`）。
2. `test` 分組項目數 **≥ 100**（若 **> 300** 會發出警告但仍可繼續評估）。
3. 所有項目結構正確、可解碼、授權合規且標註完全齊全（無缺失、無 `invalid`、無不安全路徑）。
4. 零資料洩漏（無跨 split `subject_group`，無跨項目重複 `sha256`）。
5. 三個模式所有必要門檻皆已校準（`value` 非 `null`、`calibrated: true` 且填妥 `calibration_ref`）。
6. 14 個情境在 `test` 分組的數量均達到 `config.json` 的 `min_scenario_counts` 下限。

---

## 7. 測試紀錄表

> 下表清楚區分「工具跑通（合成／假資料測試）」與「真實圖片黃金集驗收」，兩者不可混淆。

| 驗證項目 | 工具跑通（合成） | 真實圖片驗收 |
| --- | --- | --- |
| Python 單元測試（Python 3.14.2） | **已執行通過**：`python3 -m unittest discover -s scripts/pose_eval/tests -t scripts/pose_eval -v` -> 20 tests OK（PNG 8/16-bit 5 filters 往返、sips 轉換／缺 sips 報錯、PSNR 已知值與遮罩隔離、cosine NaN/零向量/dim/model、PCK/OKS 已知值、支撐漂移、veto/null 拒收、color_only、洩漏與近重複、路徑與 repo 邊界拒絕、100/305 項合成測試、synth 端到端） | **尚未進行**：需使用真實外部授權黃金集重新評估，單元測試 fixture 不代表真實相片畫質或模型能力 |
| macOS 系統 Python 3.9 相容測試 | **已執行通過**：`/usr/bin/python3 -m unittest discover -s scripts/pose_eval/tests -t scripts/pose_eval -v`（Python 3.9.6）-> 20 tests OK | **尚未進行**：需在持有者本機以外部黃金集實際跑一次 `validate` 與 `compare` |
| `synth` -> `compare` CLI 端到端實跑 | **已執行通過**：以 `--n 24 --seed 42` 產生幾何火柴人資料集並執行 `compare --baseline v1 --candidate v2`，正確輸出 `report.json` 及 `report.md`，頂部標示 `未驗收 NOT_ACCEPTED` 與 `SYNTHETIC DATA` 警告，exit code `3` | **未驗收（NOT_ACCEPTED）**：目前 repo 外尚無 100–300 張獲授權真人黃金集、真實人臉／衣著模型向量、COCO-17 關節與 VLM/人工 6 欄否決標註，亦未完成各模式校準門檻 |
