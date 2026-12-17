# ePhotoFrame 修姿離線驗收工具指南

本文件說明 ePhotoFrame 新三檔修姿模式（**矯正體態 `posture_correct`**、**優化擺姿 `pose_optimize`**、**智能美姿 `smart_beauty`**）的獨立離線驗收工具，位於 `scripts/pose_eval/`。

本工具只依賴 macOS 系統 Python 3（相容 Python 3.9+）標準庫及本機 `/usr/bin/sips`，不需伺服器、不聯網、不上傳相片、不依賴 App / Xcode / 外部套件或模型權重，可與 App 本體開發完全並行。

> **目前階段範圍**：本文件涵蓋 `[1/2]`（黃金集驗證、真實計算指標、一票否決門檻及基準與候選離線批量比較）與 `[2/2]`（本機匿名隨機 A/B 盲測與解盲統計）。**注意：兩階段離線工具跑通僅代表驗證管線正確，不等於真實相片驗收或真人自然度驗收。**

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

### 步驟 E：建立與評分本機匿名隨機 A/B 盲測會話（`ab make` / `ab score`）

```bash
# 1) 產生匿名盲測工作包（SESSION 與 KEY 必須分開且不可重疊）
#    不帶 --seed 時預設自動產生 128-bit 高熵 seed，並只寫入 KEY/unblind_key.json；
#    僅於需要重現時才手動傳入高熵 seed（例如 python3 -c 'import secrets;print(secrets.randbits(128))' 的輸出），
#    且必須與 KEY 一同嚴格保密，不可讓評分員知道。
python3 scripts/pose_eval/pose_eval.py ab make \
  --dataset "$TMP_SYNTH/ds" \
  --baseline v1 \
  --candidate v2 \
  --out "$TMP_SYNTH/ab_session" \
  --key-out "$TMP_SYNTH/ab_key"

# 2) 本機用瀏覽器直接開啟 "$TMP_SYNTH/ab_session/index.html"（file://）評分並匯出 ballot.csv
#    （或直接編輯 "$TMP_SYNTH/ab_session/ballot.csv"）

# 3) 解盲統計（輸出 ab_report.json 與 ab_report.md；解盲報告不可交給評分員）
python3 scripts/pose_eval/pose_eval.py ab score \
  --ballots "$TMP_SYNTH/ab_session/ballot.csv" \
  --key "$TMP_SYNTH/ab_key" \
  --dataset "$TMP_SYNTH/ds" \
  --out "$TMP_SYNTH/ab_report"
```

### 步驟 F：執行單元測試（Python 3.14 / macOS `/usr/bin/python3` 3.9）

```bash
python3 -m unittest discover -s scripts/pose_eval/tests -t scripts/pose_eval -v
/usr/bin/python3 -m unittest discover -s scripts/pose_eval/tests -t scripts/pose_eval -v
```

### Exit Code 定義

- `0`：`ACCEPTED`（或 `synth`／`init-config`／`ab make`／`ab score` 成功完成）。
- `1`：輸入錯誤、Schema 錯誤或安全邊界拒絕（例如資料目錄在 git repo 內、出現絕對路徑或 `..`、輸出目錄在未忽略的 repo 路徑、`KEY` 與 `SESSION` 重疊）。
- `3`：`validate` 或 `compare` 已執行並完成報表，但狀態為 **未驗收 `NOT_ACCEPTED`**（例如 `test` 少於 100 項、門檻未校準、缺失標註、偵測到資料洩漏、情境覆蓋不足或合成資料）。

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

## 7. 本機匿名隨機 A/B 盲測流程、評分指引與統計解讀

> **核心原則：盲測工具跑通不等於真人自然度驗收。**
> 工具能順利產生 `index.html`、`ballot.csv` 與 `ab_report.md` 僅證明隨機化、去識別化與解盲統計管線正常運作；唯有使用獲授權的真實黃金集，由未接觸解盲金鑰的真人評測員完成獨立評分，且無顯著左右偏好時，統計結果方可視為真人自然度驗收依據。

### 7.1 盲測流程（`ab make` -> 本機評分 -> `ab score`）

1. **生成盲測會話（`ab make`）**：
   - 參數：`--dataset`、`--baseline V1`、`--candidate V2`、`--out SESSION`、`--key-out KEY`（另有可選 `--seed S`、`--split calib|test` 與 `--allow-synthetic`）。未提供 `--seed` 時預設自動產生 128-bit 高熵 seed，只寫入 `KEY/unblind_key.json`（不寫入 `SESSION`，亦不輸出於 CLI stdout）。
   - **安全邊界與不重疊規則**：`KEY` 與 `SESSION` 不得為同一目錄或互相包含；兩者皆不可位於任何 git repository 內（除非位於 `.gitignore` 已忽略的 `scripts/pose_eval/out/` 之下）。
   - **去識別與重編碼保證**：
     - 每一對以 `secrets.token_hex(10)` 產生的加密學隨機 20 字元 hex `pair_token` 命名，**與 `seed`、`item_id` 或原檔名完全無關**，絕無法由任何外部資訊重現或推導。
     - `seed` 只用於洗牌（決定 `order_index`）及公平隨機（50/50）決定左右位置（baseline vs candidate）；若手動傳入 `--seed` 供重現，必須使用高熵值並與 `KEY` 一同保密。
     - `SESSION` 內的呈現次序（`pairs/<pair_token>/` 建立順序、`ballot.csv` 列順序與 `index.html` 題目順序）一律依隨機 `pair_token` 排序，**不會透露 `order_index`**。
     - 輸出 `SESSION/pairs/<pair_token>/orig.png`、`left.png`、`right.png` 時，一律經純 PNG 解碼／重新編碼（非 PNG 會先經 `/usr/bin/sips` 轉檔），**只保留 `IHDR`/`IDAT`/`IEND` 區塊，徹底清除所有 EXIF / `tEXt` / `iTXt` / `zTXt` / `eXIf` metadata**。
     - `SESSION` 目錄內（含檔名、`ballot.csv`、`index.html` 與 PNG 位元組）絕不出現版本名、原檔名、`item_id`、`order_index` 或 `seed`；`unblind_key.json` **只會寫入 `KEY` 目錄**。
2. **本機評分（無伺服器、無外部資源）**：
   - 直接以 macOS 瀏覽器（Safari / Chrome）開啟 `SESSION/index.html`（`file://` 協定即可），無須啟動任何 HTTP 伺服器，亦不載入任何外部網路字型、腳本或樣式。
   - 評分員只應拿到 `SESSION` 目錄，**不可接觸 `KEY/unblind_key.json`、`dataset/manifest.json` 或任何 `seed`**。
   - 介面支援並排 3 格對照（原圖 / 左圖 / 右圖）與閃爍切換（按住顯示原圖）、自動暫存 `localStorage`、匯入／匯出 `ballot.csv`。亦可直接以編輯器填寫 `SESSION/ballot.csv`。
3. **解盲與統計（`ab score`）**：
   - 參數：`--ballots`（填妥的 `ballot.csv` 或含該檔的目錄）、`--key`（`unblind_key.json` 或 `KEY` 目錄）、`--dataset`、`--out`（同樣受 repo 輸出邊界檢查保護）。
   - 輸出 `ab_report.json` 與 `ab_report.md`（解盲報告含版本勝率與 `seed` 紀錄，**不可交給仍在進行盲測的評分員**）。

### 7.2 評分指引（`ballot.csv` 欄位與 1–5 分尺度）

`ballot.csv` 固定欄位為：`pair_token,choice,naturalness_left,naturalness_right,notes`。

| 欄位 | 允許值 | 評分指引 |
| --- | --- | --- |
| `pair_token` | 不可修改之隨機 token | 對應 `SESSION/pairs/<pair_token>/`。 |
| `choice` | `left` / `right` / `tie` / `both_bad` / `invalid` | 綜合姿勢改善、身份／衣著保留、背景一致與物理自然度選擇較佳者；兩者皆可且無顯著優劣選 `tie`；兩者皆出現明顯崩壞／違背物理或修壞選 `both_bad`；圖片裁切錯誤／無法判讀選 `invalid`。 |
| `naturalness_left` / `naturalness_right` | `1`–`5` 整數（`invalid` 時可留空） | **1** 嚴重解剖或背景失真；**2** 明顯瑕疵（多指、浮空、鬼影、強光影錯位）；**3** 整體尚可但有輕微修圖痕跡；**4** 自然協調、細節穩定；**5** 完全自然且無破綻。 |
| `notes` | 自由文字 | 記錄異常細節（例如：右手多指、腳底懸空、背景欄杆彎曲、強側光邊緣光暈）。 |

### 7.3 統計解讀與異常票處理規則

1. **異常票一律計為 `invalid`，絕不當作勝出**：
   - `choice` 不在 `left/right/tie/both_bad/invalid`（含空白）、`naturalness_left` 或 `naturalness_right` 超出 `1–5` 整數範圍（例如 `0`、`6`、`-1`、`3.5`、非數字）、`pair_token` 在 `unblind_key.json` 中找不到、同一 `pair_token` 在 `ballot.csv` 重複出現，或 CSV 欄位損毀，整筆投票一律計為 `invalid`；**絕不計入任一版本勝場，亦不計入自然度平均**。
2. **分層口徑（按版本 × 模式 × 情境）**：
   - `win_rate`、`tie_rate`、`both_bad_rate`、`invalid_rate` 皆以該分層總票數 `n_total` 為分母（使 `baseline勝率 + candidate勝率 + 平手率 + 拒收率 + 無效率 = 1.0`），並同時報告排除無效票後的 `win_rate_valid` 與決勝局勝率 `win_rate_decisive`（`wins / (wins + losses)`）。
   - 所有比率皆附 **Wilson 95% 信賴區間**（小樣本下仍嚴格位於 `[0, 1]`，當樣本數不足時應留意寬大的區間下界）。
   - `naturalness_mean` 與 `naturalness_n` 按版本統計各自收到的有效 `1–5` 評分。
3. **左右位置偏好檢查（`position_bias`）**：
   - 工具會核對左右呈現分佈（左=candidate vs 左=baseline）、有效左右勝出次數比例與 Wilson 95% CI、**雙尾二項檢定（$H_0: p=0.5$）`p-value`**、左右自然度均差，以及 candidate 在左／右兩側時的勝率。
   - 若有效左右勝出樣本 `>= 10` 且 `p < 0.05`，報告會標示 `left_right_position_bias_detected` 警告，提示可能存在評分員慣性點擊單側或呈現偏差，須重新檢視盲測結果。
4. **完整度檢查（`completeness`）**：
   - 若 `ballot.csv` 遺漏 `unblind_key.json` 中的配對，報告會列出 `missing_pair_tokens` 並發出警告。

---

## 8. 測試紀錄表

> 下表清楚區分「工具跑通（合成／假資料測試）」與「真實圖片黃金集驗收／真人盲測驗收」，兩者不可混淆。

| 驗證項目 | 工具跑通（合成／夾具測試） | 真實圖片與真人盲測驗收 |
| --- | --- | --- |
| Python 單元測試（Python 3.14.2） | **已執行通過**：`python3 -m unittest discover -s scripts/pose_eval/tests -t scripts/pose_eval -v` -> 33 tests OK（涵蓋 `[1/2]` 23 項指標／門檻／PNG／洩漏／合成報表測試與 `[2/2]` `test_ab.py` 10 項測試：同 seed 僅重現洗牌與左右調換、200 對左右平衡、解盲還原與 PNG metadata 清除、SESSION 零名稱與零 seed／order_index 洩漏及無外連、token 不可由 seed 重現且呈現次序依 sorted(token) 與 order_index 脫鈎、預設自動產生 128-bit 高熵 seed 且只寫入 KEY、假 repo 內 KEY/SESSION 重疊及邊界拒絕、勝率／平手／無效／拒收與 Wilson 95% CI 及自然度已知值、左右偏差檢定、異常 ballot 處理、`synth -> ab make -> ab score` CLI 端到端） | **尚未進行**：需使用真實外部授權黃金集與真人獨立盲測重新驗證，單元測試 fixture 不代表真實相片畫質或真人自然度 |
| macOS 系統 Python 3.9 相容測試 | **已執行通過**：`/usr/bin/python3 -m unittest discover -s scripts/pose_eval/tests -t scripts/pose_eval -v`（Python 3.9.6）-> 33 tests OK | **尚未進行**：需在持有者本機以外部黃金集實際跑一次 `validate`、`compare` 與真人盲測 |
| `synth` -> `compare` CLI 端到端實跑 | **已執行通過**：以 `--n 12 --seed 42` 產生幾何火柴人資料集並執行 `compare --baseline v1 --candidate v2`，正確輸出 `report.json` 及 `report.md`，狀態標示 `NOT_ACCEPTED` 與 `synthetic_dataset_not_for_real_acceptance`，exit code `3` | **未驗收（NOT_ACCEPTED）**：目前 repo 外尚無 100–300 張獲授權真人黃金集、真實人臉／衣著模型向量、COCO-17 關節與 VLM/人工 6 欄否決標註，亦未完成各模式校準門檻 |
| `synth` -> `ab make` -> `ab score` CLI 實跑 | **已執行通過**：以 `--n 12 --seed 42` 產生合成集並執行不帶 `--seed` 之 `ab make`（回傳 `seed_source: "auto"`，stdout 與 `SESSION` 均無 seed）及 `ab score`，正確產生無洩漏之 `SESSION`、獨立 `KEY/unblind_key.json`、`ab_report.json` 及 `ab_report.md`（含 `SYNTHETIC DATA` 警告與非自然度驗收聲明），exit code `0` | **未驗收**：**盲測工具跑通不等於真人自然度驗收**；尚未在真實授權黃金集上進行真人雙盲評分與統計檢定 |
