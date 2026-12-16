# ePhotoFrame

原生 SwiftUI Universal iOS / iPadOS 相框應用程式（介面語言：香港繁體中文）。採用 Local-first 架構保留原相，將**加入相片**、可選 **AI 修圖**（預設直連官方 Google Gemini，亦可於設定頁自訂 Gemini 相容 HTTPS 代理）及**傳送至相框**（iCloud 私有文件同步與附近裝置加密傳送，詳見 [同步機制與真機設定指南](docs/SYNC.md)）拆分為三個獨立流程。

---

## 使用說明

App 頂部分為「相片」與「相框」兩頁，**加入相片**、**AI 修圖**與**傳送**各自獨立，不相依賴：

1. **加入相片（只存本機）**
   - 在「相片」頁點按「加入相片」／「選擇相片」（或右上角選單的「加入相片」）從系統相簿匯入相片；另一分頁「相框」負責播放收到的相片。
   - 相片只會以原始位元組存到本機，**不會**自動啟動 AI 修圖或傳送到相框；可於相片頁預覽、長按檢視原相、開啟「實景預覽」、移除相片或復原／重做。
2. **AI 修圖（「開始修圖」獨立入口）**
   - 在「相片」頁的「AI 修圖」卡選擇「這張相片」或「全部 N 張」，開關「畫質修復」、「智能擴圖」、「自然修姿」及「修姿選項」；切換相片或調整選項不會發出網絡請求。
   - 按下獨立的「開始修圖」按鈕（顯示對應範圍或數量；如 AI 修圖已關閉或未選適用效果會說明原因並停用，不會空轉）。
   - 系統先在本機核對快取與適用條件（不傳相片）；僅當確需新請求時才檢查 API Key 並進入同意畫面（列明實際上傳張數、預計請求次數、可能收費及連線路線），經同意後逐張處理。過程不要求選目的地或觸發附近搜尋與傳送，中途可隨時停止並保留已完成結果；有未完成附近傳送時亦可如常修圖，不改動原有續傳紀錄。
   - 完成後可在結果頁按「比較原相」對比原相與修圖，並按「完成，返回相片」回到「相片」頁查看更新預覽。
3. **傳送（只選本機版本與目的地）**
   - 在「相片」頁按「傳送 N 張相片」（如有未完成附近傳送另設「繼續傳送 N 張」入口），全程只選擇本機現有版本與目的地（iCloud（同一 Apple ID）或附近裝置）。
   - 若本機未有修圖檔，會直接進入「選擇目的地」；若已有修圖檔，可選「使用已有修圖」（只套用符合目前設定的修圖，其餘用原相）、「逐張比較」（逐張混合原相、符合設定的修圖或明確選用「舊修圖」）或「全部用原相」（保留本機修圖，今次只傳原相），並於目的地畫面顯示實際「原相／修圖」張數。

---

## 從 Clean Checkout 建置、測試與啟動

### 需求環境
- macOS 搭配 Xcode（支援 iOS 18.0+ SDK 及已安裝的 iPhone / iPad Simulator）
- 無須任何外部套件（無 SPM / CocoaPods 依賴），亦無須登入 Apple ID 或設定付費開發者 Team 即可於模擬器建置及執行全部測試。

### 一鍵執行完整驗證（建議）
```bash
./scripts/ci.sh
```
`scripts/ci.sh` 會自動執行以下流程：
1. 使用 `xcrun simctl list -j` 動態選取本機已安裝的最新 iPhone 與 iPad 模擬器，並印出實際使用的裝置名稱與 UDID。
2. 以 ad-hoc 簽署（`CODE_SIGN_IDENTITY="-"`、`DEVELOPMENT_TEAM=""`）建置 `ePhotoFrame.xcodeproj`（scheme：`ePhotoFrame`，`derivedDataPath` 置於 `build/`）。
3. 執行 `ePhotoFrameTests` 全部單元測試（全程使用 `URLProtocol` mock，不會連網呼叫收費 API）。
4. 將 App 安裝並啟動於 iPhone 及 iPad 模擬器（附帶 `--ephemeral-storage` 暫存參數），確認啟動後數秒進程仍穩定存活。

### 手動 `xcodebuild` 指令參考
```bash
# 建置（模擬器無須付費簽署）
xcodebuild build \
  -project ePhotoFrame.xcodeproj \
  -scheme ePhotoFrame \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build \
  CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM="" CODE_SIGN_STYLE=Manual

# 執行測試（請替換為本機可用的模擬器名稱或 UDID）
xcodebuild test \
  -project ePhotoFrame.xcodeproj \
  -scheme ePhotoFrame \
  -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath build \
  CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM="" CODE_SIGN_STYLE=Manual
```

---

## 專案設定與自訂 Bundle ID（真機部署）

- 專案預設使用佔位 Bundle ID：`com.example.ePhotoFrame`（測試 target 為 `com.example.ePhotoFrameTests`），且 `DEVELOPMENT_TEAM` 留空。
- 如需部署至實體 iPhone / iPad 並啟用真機 iCloud Documents 同步：
  1. 在 Xcode 開啟 `ePhotoFrame.xcodeproj`。
  2. 選取 `ePhotoFrame` target -> **Signing & Capabilities**。
  3. 選擇你的 Apple Developer Team，並將 `PRODUCT_BUNDLE_IDENTIFIER` 改為你的唯一識別碼（例如 `com.yourname.ePhotoFrame`）；`ePhotoFrameTests` 的 Bundle ID 亦請同步更新。
  4. `ePhotoFrame/Resources/ePhotoFrame.entitlements` 已配置真機 iCloud Documents 容器 `iCloud.$(PRODUCT_BUNDLE_IDENTIFIER)`，切換成你的 Bundle ID 後即可配合 iCloud 使用。
- 更多關於 iCloud 私有同步、附近裝置加密傳輸、模擬器限制及私隱保護細節，請參閱 [同步機制與真機設定指南（docs/SYNC.md）](docs/SYNC.md)。

---

## Gemini API Key 設定、連線路線與私隱說明

### 預設直連、自訂代理與端點組裝
- App 不會預先內置任何 API Key 或私人代理端點，亦不建立新後端；新安裝及由舊版升級皆預設為**直連 Google**。
- 使用者可於設定頁自行輸入個人 Google Gemini API Key，並在「Gemini 連線」切換 **「直連 Google（預設）／自訂代理」**：
  - **直連 Google（預設）**：直接連線至官方基址 `https://generativelanguage.googleapis.com/v1beta`，使用模型 `gemini-nano-banana-3`。
  - **自訂代理**：不預填任何網址（僅顯示佔位範例 `https://proxy.example.com`），只在切換至此模式時顯示輸入欄；僅接受你信任的 Gemini 相容 HTTPS 基址（例如 `https://proxy.example.com` 或 `https://proxy.example.invalid/v1beta`），須經確認儲存後才生效，並可隨時切換回直連或刪除已儲存的代理設定（刪除代理設定時會保留 API Key）。
- **基址正規化與拒絕規則**（`GeminiEndpoint`）：
  - 合法的標準域名基址可選擇性附帶連接埠（`1–65535`，不可有前導零）、安全路徑前綴、結尾斜線及結尾 `/v1beta`；系統會自動正規化為單一 `/v1beta` 結尾，不會重複疊加 `/v1beta`。
  - 一律拒絕以下輸入：留空、非 `https://` 協定（如 `http://`）、缺少主機名稱、帳號或密碼（`@`）、查詢參數（`?`）、片段識別符（`#`）、反斜線（`\`）、空白或控制字元、百分號編碼（`%`）、非 ASCII 字元或國際化域名（IDN／`xn--`）、IP 位址或數字／十六進位混淆寫法、單段或不合規域名（含開首點、結尾點或連續點）、無效連接埠、不安全路徑（如 `//`、`.`、`..`），以及重複或置於路徑中段的 `/v1beta`。
- 每次發出請求前都會即時讀取已確認的連線路線，並相對於該正規化基址組裝端點，絕不自動 fallback 至另一主機，亦阻止跨站 HTTP 重新導向（`3xx`，回傳 `GEM-REDIRECT-BLOCKED`）以防洩漏相片與金鑰：
  - 相片修圖：相對路徑 `POST interactions`（接續於已確認的 `/v1beta` 基址之後；附 `x-goog-api-key`、`Api-Revision: 2026-05-20`、`X-Ios-Bundle-Identifier`）。
  - 手動檢查連線：相對路徑 `GET models/gemini-nano-banana-3`（接續於已確認的 `/v1beta` 基址之後；附 `x-goog-api-key`、`X-Ios-Bundle-Identifier`）。App 會驗證回應中的模型名稱，拒絕網頁、錯誤訊息或其他模型的資料。
- 傳送到相框與 AI 修圖完全獨立：無論是否開啟 AI 修圖、有否設定 API Key 或連線路線，皆可直接傳送本機原相或已有修圖，過程不會讀取 Key 或路線，亦不會呼叫 Gemini。

### 逐步串行修圖、失敗重試與舊修圖
- **逐項串行多次請求**：每張相片先依原相與目前選項確定有效步驟（原相已是 `4:3` 會略過「智能擴圖」；未偵測到人物會略過「自然修姿」），再按 **畫質修復 → 智能擴圖 → 自然修姿** 逐項串行處理。每個有效功能發出一次獨立 Gemini 請求（單一功能 prompt，只在「智能擴圖」一步要求 `4:3` 畫幅；多選「修姿選項」仍屬同一修姿步驟），因此每張相片**最多三次請求**、每次均可能收費。
- **接力上傳與中斷檢查**：第一步上傳原相，後續步驟上傳上一步實際回傳的圖片及對應 MIME 格式，保留前面成果與畫幅。每次請求前皆會檢查取消狀態、設定與原相有否變更，以及路線是否仍與已同意路線一致（改路須重新同意並由原相開始）。
- **失敗由失敗步驟重試**：任何一步失敗即停止該相片後續步驟，不會自動重試，亦不會將中間圖冒充完整成品；原相維持不變。畫面會標明當前相片及步驟，按「重試」會優先從失敗步驟繼續以免重複扣費，亦可按「略過這張」或「停止並保留已完成的修圖」。
- **多步指紋去重與「舊修圖」保護**：全部適用步驟完成後才另存最終修圖檔。多步指紋按原相 SHA-256、流程版本、有序步驟及修姿樣式（勾選次序不影響指紋）、Prompt 版本、模型名稱與 API 版本計算；相同指紋的本機修圖會直接重用，避免重複扣費。舊合併請求或舊設定產生的修圖因指紋不符會標示為**舊修圖**，預設不自動套用，須於傳送的「逐張比較」明確選「用舊修圖」才會傳送。
- **自然修姿**：於修圖卡選「這張相片」或「全部 N 張」後，可開啟「修姿選項」自由多選（「自然顯瘦」、「矯正體姿」、「明顯修身」、「優化擺姿」，預設只選「矯正體姿」，清除後套用會關閉修姿，重開時沿用上次組合）。「自然顯瘦」與「明顯修身」同選時以「明顯修身」強度修飾腰腹、手臂及腿部，不疊加過度；「矯正體姿」在未配搭修身時保留原有身形；「優化擺姿」可獨立或配搭使用。

### 檢查已儲存的 Key
1. 在「設定」的「Gemini API Key」一欄儲存 Key。開啟設定、儲存 Key 或輸入代理草稿都不會自動發出請求；若自訂代理設定尚未確認，亦不會沿用舊路線發送檢查請求。
2. 畫面會顯示目前連線模式（「直連 Google」或「自訂代理」；主機名稱預設隱藏，可於「Gemini 連線」按「核對目的地」查看），並區分檢查連線與逐步上傳。按「檢查連線」後只會查詢一次模型資料，不附相片或提示詞，也不生成圖片。「可讀取模型資料」並不保證可以生成或修圖。
3. 切換路線（或進入／編輯未確認的自訂代理設定）、更換或刪除 Key 均會立即清除舊檢查結果；舊的非同步請求即使稍後才完成亦會被丟棄，不會覆蓋目前狀態。
4. 如出現 `GEM-PROXY-FORBIDDEN`（僅適用於自訂代理回傳 `403 {"error":"Forbidden"}`），請向代理管理者確認此 Key 或改回直連 Google；直連模式的 `403` 則歸類為 `GEM-PERMISSION`。如本機連線設定無法讀取或格式損壞，會顯示 `GEM-ROUTE` 並暫停 AI 請求，不會暗中轉連其他主機，可在設定頁重新讀取或重設為直連 Google。如出現 `GEM-LOCATION`，可查看 [Google 支援地區](https://ai.google.dev/gemini-api/docs/available-regions)。

### 私隱與安全原則
- **傳送到相框零 AI 接觸**：無論 iCloud 同步、附近傳送、重試或中斷續傳，傳送流程都不會讀取 Gemini API Key 或連線路線，亦不會執行 AI 檢查、要求 AI 同意或呼叫 Gemini。
- **只存本機 Keychain 與停用 HTTP 快取**：API Key 與連線路線（自訂 URL 及所選模式）均僅寫入裝置本機 Keychain（`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`、`kSecAttrSynchronizable = false`，屬 `ThisDeviceOnly`、不同步且不隨裝置備份或遷移匯出），**永遠不會**寫入 repo、程式碼日誌、錯誤訊息、`UserDefaults`、iCloud、附近裝置傳送資料、系統分享或 CI 環境變數，亦不會放入 URL 查詢參數；所有 `GET`／`POST` 預設使用無 `URLCache` 的 ephemeral session 並忽略及禁止寫入 `URLCache`，避免敏感資料落盤或換 Key 後沿用舊快取。
- **原相不覆寫與修圖結果獨立保存**：匯入的相片以原始位元組（bytes）原子寫入 `Application Support/ePhotoFrame/originals/`，AI 修圖結果另存於 `processed/`，**絕不覆寫原相**；重開 App 後本機已儲存的修圖仍可直接使用與比較。
- **明確同意先上傳與路線鎖定**：僅在「AI 修圖」流程確需新請求時才會顯示同意畫面，列明實際上傳張數、預計請求次數（每張最多三次、可能收費）及連線模式（「直連 Google」為直接上傳至 Google Gemini；「自訂代理」則說明 API Key、原相及各步修圖會先經該代理轉交 Google；請求設為 `store: false`）。主機名稱預設隱藏，可按「顯示主機以核對」查看；確認並鎖定路線後才發出請求，中途改路須重新同意，絕不自動 fallback 至另一主機。任何路線讀取失敗、缺少 Key、網路錯誤或取消操作只會影響當前修圖流程，隨時可略過、停止或獨立前往傳送。
- **安全錯誤分類與防洩漏**：`GeminiErrorClassifier` 與 `AIError` 會區分自訂代理拒絕存取（`GEM-PROXY-FORBIDDEN`，僅限自訂代理的 `403 {"error":"Forbidden"}`）、本機路線設定不可用（`GEM-ROUTE`）、檔案過大（`413`）、無效 Key／iOS 應用程式限制、所在地不支援、權限（`GEM-PERMISSION`）或前置條件等類別，僅顯示受控預設香港繁體中文說明與固定 `GEM-*` 代號；未知 400 不猜測原因亦不鼓勵盲目重試，且絕不把伺服器原文、金鑰、自訂代理路徑、相片或 prompt 寫入 UI 或日誌。

---

## 附近傳送中斷續傳與本機版本選擇

- **「繼續傳送」**：附近傳送中斷後重開 App 或傳送畫面時，會顯示「繼續傳送 N 張」入口；重新選擇附近裝置並取得對方明確接受後，直接沿用已保存的本機檔案補傳未確認相片，毋須重跑 AI 檢查或呼叫 Gemini（詳見 [docs/SYNC.md](docs/SYNC.md)）。
- **本機版本選擇與「舊修圖」**：發起新傳送且本機已有修圖檔時，可在版本頁選「使用已有修圖」、「逐張比較」或「全部用原相」，無須 API Key 亦不呼叫 Gemini；與目前設定不符或屬舊合併請求的修圖會標示為「舊修圖」，須於逐張比較中明確選「用舊修圖」才會傳送。

---

## 真機能力與模擬器限制

| 功能項目 | 實體裝置（已設定 Team） | iOS 模擬器 / CI 環境 |
| --- | --- | --- |
| 本機相片落盤與復原／重做 | 完整支援 | 完整支援（CI 啟動使用 `--ephemeral-storage` 暫存資料夾） |
| Keychain API Key 儲存 | 完整支援 | 透過 ad-hoc 簽署（`-`）與模擬器 entitlements 完整支援並通過測試 |
| iCloud Documents 同步 | 使用 `ePhotoFrame.entitlements`（需付費 Team） | 建置自動套用無 iCloud 權限的 `ePhotoFrame-Simulator.entitlements` 以便免簽署編譯 |
| 附近裝置同步（Bonjour / 區域網絡） | 完整支援（`Info.plist` 已含 `_epf-sync._tcp` / `_epf-sync._udp`） | 模擬器受限於虛擬網卡與 Bonjour 探索限制，需以實體機跨機驗證 |
| Vision 人物偵測（自然修姿判斷） | 使用 Neural Engine / GPU 加速 | 模擬器可執行框架，單元測試另提供 `PersonDetector` mock 確保穩定 |
| Gemini AI API (`gemini-nano-banana-3`) | 需使用者於裝置輸入個人有效 API Key | **CI 與單元測試全面使用 `URLProtocol` mock**，絕不實際呼叫收費 API |

---

## CI 說明

- GitHub Actions 設定檔位於 `.github/workflows/ci.yml`：
  - 於 `pull_request` 及 `push` 至 `main` 分支觸發。
  - 使用 GitHub-hosted runner（`runs-on: macos-26`）。
  - 設定最小權限 `permissions: contents: read`，不使用任何 repository secrets。
  - 由 clean checkout 執行 `./scripts/ci.sh` 完成編譯、測試與雙平台模擬器啟動驗證。
