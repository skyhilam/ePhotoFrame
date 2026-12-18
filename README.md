# ePhotoFrame

ePhotoFrame 是原生 SwiftUI iOS / iPadOS 相框，採用香港繁體中文。匯入後原相保留在本機，可用 iCloud 私有文件同步或附近裝置加密傳送到相框，再由相框輪播。詳見[同步機制與真機設定指南](docs/SYNC.md)。

**匯入、同步、傳送及輪播毋須開啟 AI 或設定 Key，同步與傳送協議維持不變。** 相片頁只保留可選的「自然修姿」，「畫質修復」及「智能擴圖」暫時收起並停用。只有完成本機檢查並經你明確同意上傳及請求上限後，才會上傳相關資料。

---

## 使用說明

1. **加入相片（只存本機）**
   - 在「相片」頁點按「選擇相片」或右上角選單的「加入相片」，從系統相簿匯入。匯入不會自動修姿或傳送。
   - 左右掃切換相片，長按查看原相，亦可開啟「實景預覽」、移除相片、復原或重做。切換至「相框」頁即可輪播。
2. **自然修姿（可選）**
   - 選「這張相片」或「全部 N 張」，開啟「自然修姿」，並單選三種互斥檔位之一：**「矯正體態」**（預設最低檔，微修原本動作及改善寒背／肩線／頭前傾；預計 1 張候選，每張最多 3 次請求）、**「優化擺姿」**（維持場景、支撐與手持物，配合目標骨架引導調整自由肢體；預計 1 張候選，每張最多 3 次請求）或**「智能美姿」**（同場景重新設計兩套不同自然動作與構圖；平行獨立產生 2 張候選，每張最多 5 次請求）。更改批次設定時，如有個別設定，可選「只改未設定」或「全部覆寫」。更改設定不會上傳相片。
   - 按「開始修姿」後先在本機免費檢查（沿用已有版本或本機略過的相片計 0 次請求；若只欠缺較高檔位所需身體關節，會建議可改試「矯正體態」，絕不自動升檔或暗中加費）。只有需要新請求時才檢查 Key，並在同意頁清楚列出各類上傳內容（原相分析、修圖及「優化擺姿」所需的姿勢引導圖、以及原相連修圖結果送去檢查）、收件方、預計候選數及實際最大請求次數上限。確認後逐張處理，可能收費，失敗不會自動重試。
   - 候選先暫存於本機私有目錄並經自動檢查淘汰及排序；點選候選並拖動分隔線比較原相後，只有按「選用這張」才會另存正式修圖，亦可選擇「保留原相」或「全部放棄」（「智能美姿」若只餘 1 張可用候選亦會清楚告知）。修姿不會啟動傳送或更改續傳紀錄。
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
  - **直連 Google（預設）**：直接連線至官方基址 `https://generativelanguage.googleapis.com/v1beta`，使用圖像編輯模型 `gemini-nano-banana-3` 及多模態結構化文字模型 `gemini-3.8-flash`。
  - **自訂代理**：不預填任何網址（僅顯示佔位範例 `https://proxy.example.com`），只在切換至此模式時顯示輸入欄；僅接受你信任的 Gemini 相容 HTTPS 基址（例如 `https://proxy.example.com` 或 `https://proxy.example.invalid/v1beta`），須經確認儲存後才生效，並可隨時切換回直連或刪除已儲存的代理設定（刪除代理設定時會保留 API Key）。
- **基址正規化與拒絕規則**（`GeminiEndpoint`）：
  - 合法的標準域名基址可選擇性附帶連接埠（`1–65535`，不可有前導零）、安全路徑前綴、結尾斜線及結尾 `/v1beta`；系統會自動正規化為單一 `/v1beta` 結尾，不會重複疊加 `/v1beta`。
  - 一律拒絕以下輸入：留空、非 `https://` 協定（如 `http://`）、缺少主機名稱、帳號或密碼（`@`）、查詢參數（`?`）、片段識別符（`#`）、反斜線（`\`）、空白或控制字元、百分號編碼（`%`）、非 ASCII 字元或國際化域名（IDN／`xn--`）、IP 位址或數字／十六進位混淆寫法、單段或不合規域名（含開首點、結尾點或連續點）、無效連接埠、不安全路徑（如 `//`、`.`、`..`），以及重複或置於路徑中段的 `/v1beta`。
- 每次發出請求前都會即時讀取已確認的連線路線，並相對於該正規化基址組裝端點，絕不自動 fallback 至另一主機，亦阻止跨站 HTTP 重新導向（`3xx`，回傳 `GEM-REDIRECT-BLOCKED`）以防洩漏相片與金鑰：
  - 自然修姿：規劃（`gemini-3.8-flash`，`response_format` `type: "text"`、`mime_type: "application/json"`）、圖像編輯（`gemini-nano-banana-3`）及視覺驗收（`gemini-3.8-flash`）**經同一條已確認路線及同一把 API Key** 走相對路徑 `POST interactions`（接續於已確認的 `/v1beta` 基址之後；附 `x-goog-api-key`、`Api-Revision: 2026-05-20`、`X-Ios-Bundle-Identifier`），全部設定 `store: false`，**絕不另傳第三方服務，亦絕不靜默 fallback 至其他模型或主機**。
  - 手動檢查連線：相對路徑 `GET models/gemini-nano-banana-3`（接續於已確認的 `/v1beta` 基址之後；附 `x-goog-api-key`、`X-Ios-Bundle-Identifier`）。App 會驗證回應中的模型名稱，拒絕網頁、錯誤訊息或其他模型的資料。
- 匯入、輪播及傳送本機原相或已有版本不會讀取 Key 或修姿路線，亦不會呼叫 Gemini，同步與傳送協議維持不變。

### 自然修姿、本機閘門與啟發式保真驗收

- **三種互斥檔位**：新相與未含新欄位的舊設定一律預設只選最低檔**「矯正體態」**（保留原構圖與身形，按實際幾何偏差改善肩線、寒背及頭前傾，挺胸開肩自然帶動頭頸；不瘦身美顏、不強行擺正正常斜角，無明確可改善處優先保持原貌；預計 1 張候選，最多 3 次請求）。另可單選**「優化擺姿」**（維持場景、動作意圖、支撐與手持物，依本機分析與規劃產生可動／固定關節約束與比例化目標骨架引導圖輔助編輯，並比較回圖與目標關節誤差，非 ControlNet；預計 1 張候選，最多 3 次請求）或**「智能美姿」**（在同一場景重新設計兩套不同自然動作與構圖，由同一原相平行獨立生成，限併發 2 絕不串接，淘汰後排序並由用戶比較選用或全棄；預計 2 張候選，最多 5 次請求）。關閉修姿或總開關時會保留所選檔位。
- **上傳前先在本機檢查**：App 按 EXIF 方向校正旋轉及鏡像，以 Apple Vision 偵測臉部關鍵點與 19 點人體骨架（並於需要時分析手部關節及人物前景遮罩），處理裁切與長寬比例。實機沿用系統加速，模擬器在支援時選用 CPU。若屬無人、緊貼多人、小臉、模糊、極端廣角、嚴重遮擋或缺少該檔位所需關節，於可判定的最早階段停止（計 0 次請求、不上傳），列出原因或建議降級至「矯正體態」，絕不自動變更設定、升檔或加費；本機亦避免把正常拍攝斜角誤判為生理或體態問題。
- **同意上限與模型角色分離**：規劃者（`PosePlanSchema`）、圖像編輯（Nano Banana 3）與視覺驗收者（`PoseJudgeSchema`）嚴格分離角色、模型與允許欄位，驗證 schema、數值範圍、數量及拒絕回應，並指令忽略相片或回應中任何疑似指令文字；絕不容許回傳內容改變路線、模型、預算或執行操作。每次開始前於同意頁揭露上傳類別（原相分析、編輯與所需引導圖、原相＋候選檢查）、收件方、候選數及請求上限（矯正體態／優化擺姿 3 次、智能美姿 5 次；批次按需加總；沿用快取或略過計 0 次），經明確同意後執行且絕不自動重試或暗中追加。停止或失敗後已送出的請求仍可能收費。
- **啟發式多維度保真驗收、對齊局部合成與安全出圖**：容許頭頸隨身體合理平移及輕微俯仰旋轉，完整保留身份、五官、視線、微表情與身材。本機先於臉部關鍵點相似變換對齊後的標準臉框檢查外觀（HOG／ZNCC／局部色彩）、五官殘差、表情及視線，結合全身比例、手指、腳接地、支撐連續性、重心與姿態／目標關節達成度，以及經單應性對齊與人物／遮擋區分離後的背景保留區結構及直線一致性，並配合視覺驗收作一票否決；**所有分數只作淘汰後排序參考，屬於啟發式幾何與像素指標，並非 ArcFace 生物辨識、臨床診斷或美學認證**。在符合殘差與表情門檻時可套用對齊後內臉區配色羽化局部保真合成（絕不貼回舊座標或破壞頸部過渡），並以原相直立方向、解像度、廣色域及 16-bit 色彩保真編碼為無損 PNG。所有候選只寫入本機私有暫存並於棄用、取消、改設定／改路線或重啟時清除，唯明確按「選用這張」才經原子儲存寫入正式版本。
- **指紋、快取與舊設定相容**：v4 指紋包含原相 SHA-256 及 `ProtectedPoseSignature`（含管線版本 `v4`、檔位意圖、規劃與編輯／驗收模型、schema／提示版本與 `Api-Revision`）。僅符合現行 v4 簽名與指紋的修圖（或同步 `.received`）才自動預設採用；舊版 v3 `PoseStyle` 簽名、`.legacyLocal` 及舊「畫質修復／智能擴圖」欄位絕不自動採用或於升級／開關／復原時復活，但舊本機修圖檔仍可於「逐張比較」明確手動選用。

### 檢查已儲存的 Key
1. 在「設定」的「Gemini API Key」一欄儲存 Key。開啟設定、儲存 Key 或輸入代理草稿都不會自動發出請求；若自訂代理設定尚未確認，亦不會沿用舊路線發送檢查請求。
2. 畫面會顯示目前連線模式（「直連 Google」或「自訂代理」；主機名稱預設隱藏，可於「Gemini 連線」按「核對目的地」查看），並區分檢查連線與修姿上傳。按「檢查連線」後只會查詢一次模型資料，不附相片或提示詞，也不生成圖片。「可讀取模型資料」並不保證可以生成或修圖。
3. 切換路線（或進入／編輯未確認的自訂代理設定）、更換或刪除 Key 均會立即清除舊檢查結果；舊的非同步請求即使稍後才完成亦會被丟棄，不會覆蓋目前狀態。
4. 如出現 `GEM-PROXY-FORBIDDEN`（僅適用於自訂代理回傳 `403 {"error":"Forbidden"}`），請向代理管理者確認此 Key 或改回直連 Google；直連模式的 `403` 則歸類為 `GEM-PERMISSION`。如本機連線設定無法讀取或格式損壞，會顯示 `GEM-ROUTE` 並暫停 AI 請求，不會暗中轉連其他主機，可在設定頁重新讀取或重設為直連 Google。如出現 `GEM-LOCATION`，可查看 [Google 支援地區](https://ai.google.dev/gemini-api/docs/available-regions)。
5. 如修姿暫停並顯示 `HTTP 400 · GEM-REQUEST`，可按階段判斷哪個請求被拒。「分析原相」是規劃姿勢，「生成候選」是編輯相片，「檢查結果」是驗收候選。提示會區分結構化輸出格式過於複雜或不受支援、已知欄位不被接受，以及未能定位欄位。可略過該相片，已送出的請求仍可能收費。
   本版已精簡修姿規劃的結構化 schema，保留本機驗證。請求及錯誤處理只以合成資料和本機 URLProtocol mock 驗證，未在真實代理重現，原先被拒的確切原因仍未確認。

### 私隱與安全原則
- **傳送到相框零 AI 接觸**：無論 iCloud 同步、附近傳送、重試或中斷續傳，傳送流程都不會讀取 Gemini API Key 或連線路線，亦不會執行 AI 檢查、要求 AI 同意或呼叫 Gemini。
- **只存本機 Keychain 與停用 HTTP 快取**：API Key 與連線路線（自訂 URL 及所選模式）均僅寫入裝置本機 Keychain（`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`、`kSecAttrSynchronizable = false`，屬 `ThisDeviceOnly`、不同步且不隨裝置備份或遷移匯出），**永遠不會**寫入 repo、程式碼日誌、錯誤訊息、`UserDefaults`、iCloud、附近裝置傳送資料、系統分享或 CI 環境變數，亦不會放入 URL 查詢參數；所有 `GET`／`POST` 預設使用無 `URLCache` 的 ephemeral session 並忽略及禁止寫入 `URLCache`，避免敏感資料落盤或換 Key 後沿用舊快取。
- **原相不覆寫與修圖結果獨立保存**：匯入的相片以原始位元組（bytes）原子寫入 `Application Support/ePhotoFrame/originals/`，修姿結果另存於 `processed/`，**絕不覆寫原相**；重開 App 後本機已儲存的修圖仍可直接使用與比較。
- **確認後才上傳**。直連時，API Key 與列明的資料（原相、所需的目標骨架引導圖及候選修圖結果）會直接傳送至 Google Gemini。選用自訂代理時，代理可讀取 Key 及該等資料，再轉交 Google。請求設為 `store: false`。主機名稱預設隱藏，可按「顯示主機以核對」查看。中途改路須重新確認，不會自動切換主機。缺少 Key、路線無法讀取或網絡錯誤不影響獨立傳送。
- **安全錯誤分類與防洩漏**：`GeminiErrorClassifier` 與 `AIError` 會區分自訂代理拒絕存取（`GEM-PROXY-FORBIDDEN`，僅限自訂代理的 `403 {"error":"Forbidden"}`）、本機路線設定不可用（`GEM-ROUTE`）、檔案過大（`413`）、無效 Key／iOS 應用程式限制、所在地不支援、權限（`GEM-PERMISSION`）或前置條件等類別，僅顯示受控預設香港繁體中文說明與固定 `GEM-*` 代號；未知 400 不猜測原因亦不鼓勵盲目重試，且絕不把伺服器原文、金鑰、自訂代理路徑、相片或 prompt 寫入 UI 或日誌。

---

## 附近傳送中斷續傳與本機版本選擇

- **「繼續傳送」**：附近傳送中斷後重開 App 或傳送畫面時，會顯示「繼續傳送 N 張」入口；重新選擇附近裝置並取得對方明確接受後，直接沿用已保存的本機檔案補傳未確認相片，毋須重跑 AI 檢查或呼叫 Gemini（詳見 [docs/SYNC.md](docs/SYNC.md)）。
- **預設版本**。預覽、縮圖、輪播及新傳送不會自動採用舊版或未受保護的本機修圖，包括舊版 v3 `PoseStyle` 修姿、舊單獨修姿、高清或擴圖。總開關開啟時，預設僅採用符合現行 v4 檔位與簽名的修姿，亦沿用同步接收版本（即使該相片未開啟修姿）。總開關關閉或沒有適用版本時用原相。縮圖及輪播不會逐幀雜湊大圖或執行 Vision。
- **明確選擇仍有效**。舊版檔案不會因升級而刪除，可在「逐張比較」選「用舊修圖」。續傳沿用已確認的檔案與版本，不會重新選圖。

---

## 真機能力與模擬器限制

| 功能項目 | 實體裝置（已設定 Team） | iOS 模擬器 / CI 環境 |
| --- | --- | --- |
| 本機相片落盤與復原／重做 | 完整支援 | 完整支援（CI 啟動使用 `--ephemeral-storage` 暫存資料夾） |
| Keychain API Key 儲存 | 完整支援 | 透過 ad-hoc 簽署（`-`）與模擬器 entitlements 完整支援並通過測試 |
| iCloud Documents 同步 | 使用 `ePhotoFrame.entitlements`（需付費 Team） | 建置自動套用無 iCloud 權限的 `ePhotoFrame-Simulator.entitlements` 以便免簽署編譯 |
| 附近裝置同步（Bonjour / 區域網絡） | 完整支援（`Info.plist` 已含 `_epf-sync._tcp` / `_epf-sync._udp`） | 模擬器受限於虛擬網卡與 Bonjour 探索限制，需以實體機跨機驗證 |
| Vision 臉部關鍵點、骨架及人物偵測 | 使用系統預設加速 | 真實 Vision 在支援時選用 CPU，偵測失敗會安全略過。單元測試以合成圖、注入的偵測器及假回圖驗證方向、五官幾何及拒收規則 |
| Gemini AI API (`gemini-nano-banana-3` / `gemini-3.8-flash`) | 需使用者於裝置輸入個人有效 API Key | **CI 與單元測試全面使用 `URLProtocol` mock**，絕不實際呼叫收費 API |

### 未驗證範圍
- **真實 API Key 與實網請求**：所有自動化測試及 CI 僅以 `URLProtocol` mock 及注入式回應驗證協定與錯誤處理，未使用真實 Google Gemini API Key 連線至正式端點。
- **真實相片修圖效果**：測試只採用合成人像及幾何／像素測試圖驗證流程與閘門，未以真實人物相片於實機評估實際生成畫質、姿勢自然度與外觀表現。
- **實際計費與配額扣費**：本機與 CI 不會產生真實賬單或 API 收費，請求次數上限（`3`／`3`／`5`）及停止／失敗扣減僅透過模擬預算器與測試樁驗證。
- **實機效能與硬件加速**：模擬器上的 Vision 分析在支援時強制或優先選用 CPU，尚未於實體 iPhone／iPad 量測 Neural Engine／GPU 推論耗時、記憶體峰值與發熱，亦未跨實體機實測 Bonjour 或 iCloud 同步。

---

## CI 說明

- GitHub Actions 設定檔位於 `.github/workflows/ci.yml`：
  - 於 `pull_request` 及 `push` 至 `main` 分支觸發。
  - 使用 GitHub-hosted runner（`runs-on: macos-26`）。
  - 設定最小權限 `permissions: contents: read`，不使用任何 repository secrets。
  - 由 clean checkout 執行 `./scripts/ci.sh` 完成編譯、測試與雙平台模擬器啟動驗證。
