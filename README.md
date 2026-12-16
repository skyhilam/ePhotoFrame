# ePhotoFrame

原生 SwiftUI Universal iOS / iPadOS 相框應用程式（介面語言：香港繁體中文）。採用 Local-first 架構保留原相，支援可選 AI 自動修圖（經指定 Cloud Run 代理轉交 Google Gemini）、iCloud 私有文件同步與附近裝置加密傳送（詳見 [同步機制與真機設定指南](docs/SYNC.md)；完整介面將於後續 PR 接入）。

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

## Gemini API Key 設定與代理私隱說明

### 如何設定與代理架構
- App 不會預先內置任何 API Key，亦不建立新後端。
- 使用者須自行於 App 的設定畫面輸入個人 Google Gemini API Key，且該 Key 須已列入既有的 Cloud Run Gemini 代理白名單。
- App 預設將所有 AI 請求經固定 HTTPS 代理基址 `https://gemini-proxy-7q2xnikoga-uc.a.run.app/v1beta` 原樣轉發至 Google（不重複 `/v1beta`、不自動切換直連、並阻止跨站 HTTP 重新導向以防洩漏相片與金鑰）：
  - 相片修圖：`POST /v1beta/interactions`（附 `x-goog-api-key`、`Api-Revision: 2026-05-20`、`X-Ios-Bundle-Identifier`）。
  - 手動檢查連線：`GET /v1beta/models/gemini-nano-banana-3`（附 `x-goog-api-key`、`X-Ios-Bundle-Identifier`）。App 會驗證回應中的模型名稱，拒絕網頁、錯誤訊息或其他模型的資料。
- 不使用 AI 修圖時，可直接傳送原相，無須 API Key。

### 檢查已儲存的 Key
1. 在「設定」的「Gemini API Key」一欄儲存 Key。開啟設定或儲存 Key 都不會自動發出請求。
2. 確認第三方代理主機名後，按「檢查連線」。代理會將已儲存的 Key 轉交 Google，只查詢一次模型資料，不附相片或提示詞，也不生成圖片。「可讀取模型資料」並不保證可以生成或修圖。
3. 如出現 `GEM-PROXY-FORBIDDEN`，請確認 Key 已列入代理白名單。如出現 `GEM-LOCATION`，可查看 [Google 支援地區](https://ai.google.dev/gemini-api/docs/available-regions)。更換或刪除 Key 會清除結果，舊請求即使稍後才完成也不會覆蓋新結果。

### 私隱與安全原則
- **只存本機 Keychain 與停用 HTTP 快取**：API Key 僅寫入裝置本機 Keychain（`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`、`kSecAttrSynchronizable = false`），**永遠不會**寫入 repo、程式碼日誌、錯誤訊息、`UserDefaults`、iCloud、附近裝置同步資料或 CI 環境變數，亦不會放入 URL 查詢參數；所有 `GET`／`POST` 預設使用無 `URLCache` 的 ephemeral session 並忽略及禁止寫入 `URLCache`，避免敏感資料落盤或換 Key 後沿用舊快取。
- **原相保留與獨立處理版**：匯入的相片以原始位元組（bytes）原子寫入 `Application Support/ePhotoFrame/originals/`，AI 修圖結果另存於 `processed/`，絕不覆寫原相。
- **明確同意先上傳（明示第三方代理）**：啟用 AI 修圖時，設定、檢查與傳送前同意畫面會清楚說明 API Key 與修圖相片會經第三方代理（`gemini-proxy-7q2xnikoga-uc.a.run.app`）轉交 Google Gemini（`store: false`），每次修圖須由使用者明確同意才會發出請求；任何網路錯誤、缺少 Key 或取消操作均可直接改用原相，不自動重新提交。
- **安全錯誤分類與防洩漏**：`GeminiErrorClassifier` 與 `AIError` 會區分代理白名單拒絕（`403 {"error":"Forbidden"}`）、檔案過大（`413`）、無效 Key／iOS 應用程式限制、所在地不支援、權限或前置條件等類別，僅顯示白名單香港繁中說明與固定 `GEM-*` 代號；未知 400 不猜測原因亦不鼓勵盲目重試，且絕不把伺服器原文、金鑰、相片或 prompt 寫入 UI 或日誌。
- **自然修姿**：在修圖卡選「這張相片」或「全部」，再開啟「修姿選項」自由多選。預設只選「矯正體姿」，不會自動瘦身。清除後套用會關閉修姿，重開時沿用上次組合。每張相片仍只需一次修圖請求。
  - 「自然顯瘦」與「明顯修身」同選時，以「明顯修身」的強度修飾腰腹、手臂及腿部，強度不疊加。「矯正體姿」只在沒有配搭修身時保留原有身形。「優化擺姿」可獨立使用或配搭其他效果。
- **指紋去重避免重複扣費**：指紋按原相 SHA-256、有效修圖項目、模型名稱及 API 版本計算。修姿生效時亦計入所選組合及提示詞版本，勾選次序不影響結果。關閉修姿或未偵測到人物時沿用原有非修姿指紋。已有相同指紋的處理版本會直接重用，無須再呼叫 API。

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
