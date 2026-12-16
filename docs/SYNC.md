# ePhotoFrame 同步機制說明（iCloud 私有同步與附近裝置加密傳送）

本文件說明 `ePhotoFrame` 如何透過 **iCloud Drive 私有同步**（`ICloudDriveSync`）及 **附近裝置加密點對點同步**（`NearbySync` / MultipeerConnectivity），在完全無須自建後端的情況下，將選定的相片版本（原相或 AI 處理版）傳送至同一位使用者的 iPad 相框，並於收到後即時寫入本機相片庫及更新輪播。

---

## 1. 同步架構概覽

- **`SyncPayload`**（`ePhotoFrame/Core/Sync/SyncModels.swift`）：標準化的 Manifest JSON 描述，記錄：
  - `photo_id`（相片 UUID）
  - `version`（清單／項目版本）
  - `variant`（`original` 原相或 `processed` AI 處理版）
  - `sha256`（實際傳送檔案位元組的 SHA-256 雜湊值）
  - `filename`（經路徑清理的安全檔名）
  - `sender_device_name`（傳送裝置名稱）
  - `sent_at`（ISO-8601 傳送時間）
- **`PhotoSyncTransport` 與 `SyncCoordinator`**：統一協調雙通道同步，將狀態嚴格分開為：
  - `unconfigured`（未設定）
  - `unavailable(reason:)`（不可用，必附原因）
  - `queued(totalCount:)`（排隊中）
  - `transferring(SyncProgress)`（傳送中及進度）
  - `uploadedToICloud(photoCount:uploadedAt:)`（已上載到 iCloud；**絕不聲稱 iPad 已收到**）
  - `confirmedByPeer(peerName:photoCount:confirmedAt:)`（附近裝置已核對 SHA-256 並回傳確認 ACK）
  - `failed(reason:retryableItems:succeededPhotoIDs:)`（失敗或部分失敗，列出原因及可逐批重試的項目清單）
- **Idempotent 匯入與即時輪播更新**：`SyncImportLedger` 會將 `(syncPhotoID, sha256)` 對應的匯入紀錄持久化至 `sync-imports.json`。重複收到相同 ID 與 SHA-256 的相片時會自動略過而不會重複加入；成功寫入 `LibraryStore` 後會即時呼叫 `SlideshowController.updatePhotoCount(_:)` 更新相框輪播。

---

## 2. 真機設定步驟（Team、iCloud 容器與 Capabilities）

預設專案設定（`PRODUCT_BUNDLE_IDENTIFIER = com.example.ePhotoFrame`、`DEVELOPMENT_TEAM = ""`）讓 CI 及本機模擬器可在免付費簽署下直接編譯與執行全部測試。如需部署到實體 iPhone 與 iPad 並啟用 iCloud 私有同步，請依以下步驟設定：

1. 在 Xcode 開啟 `ePhotoFrame.xcodeproj`。
2. 選取 `ePhotoFrame` target -> **Signing & Capabilities**。
3. 在 **Team** 選擇你的 Apple Developer 帳號所屬 Team（須具備付費開發者計畫權限以註冊 iCloud 容器）。
4. 將 **Bundle Identifier**（`PRODUCT_BUNDLE_IDENTIFIER`）改為你的專屬識別碼（例如 `com.yourname.ePhotoFrame`）；同時建議同步更新 `ePhotoFrameTests` target 的 Bundle Identifier。
5. 確認 **iCloud** capability 已啟用且勾選 **iCloud Documents**，容器識別碼對應 `iCloud.$(PRODUCT_BUNDLE_IDENTIFIER)`。
6. 檢查 entitlements 設定（專案已在 Build Settings 依平台分流）：
   - **真機（`iphoneos`）**：使用 [`ePhotoFrame/Resources/ePhotoFrame.entitlements`](../ePhotoFrame/Resources/ePhotoFrame.entitlements)，保留：
     - `com.apple.developer.icloud-services`: `CloudDocuments`
     - `com.apple.developer.icloud-container-identifiers`: `iCloud.$(PRODUCT_BUNDLE_IDENTIFIER)`
     - `com.apple.developer.ubiquity-container-identifiers`: `iCloud.$(PRODUCT_BUNDLE_IDENTIFIER)`
   - **模擬器（`iphonesimulator`）**：使用 [`ePhotoFrame/Resources/ePhotoFrame-Simulator.entitlements`](../ePhotoFrame/Resources/ePhotoFrame-Simulator.entitlements)（空字典 `<dict/>`，不加入 iCloud 權限，確保免簽署及 GitHub Actions CI 可正常編譯執行）。
7. 檢查 [`ePhotoFrame/Resources/Info.plist`](../ePhotoFrame/Resources/Info.plist) 的附近裝置連線設定：
   - `NSBonjourServices` 包含 `_epf-sync._tcp` 及 `_epf-sync._udp`（與 `NearbySync.serviceType == "epf-sync"` 完全一致）。
   - `NSLocalNetworkUsageDescription` 清楚向使用者說明區域網絡授權用途。

> [!IMPORTANT]
> 實體 iPhone 與實體 iPad 必須登入**同一個 Apple ID**、開啟 **iCloud Drive**，並安裝使用**同一個 `iCloud.<BundleID>` 容器識別碼**簽署的 App，方能透過 iCloud 私有同步互通。

---

## 3. 真機能力與模擬器限制

| 同步與功能項目 | 實體 iPhone / iPad（已設 Team） | iOS 模擬器 / GitHub Actions CI |
| --- | --- | --- |
| **iCloud 私有同步**（`ICloudDriveSync`） | 完整支援：透過背景執行緒取得 `url(forUbiquityContainerIdentifier:)`，以 `NSFileCoordinator` 讀寫 `Documents/Frames/`，以 `NSMetadataQuery` 監察變更並視需要呼叫 `startDownloadingUbiquitousItem(at:)`。 | **模擬器沒有 iCloud entitlement**：背景執行緒呼叫 `FileManager.url(forUbiquityContainerIdentifier:)` 會回傳 `nil`，通道誠實標示為 `unavailable`（附原因）。**所有本機相片管理、AI 流程及輪播功能照常運作，不會崩潰或誤報成功。** |
| **iCloud 上載狀態判斷** | 只有 `NSMetadataUbiquitousItemIsUploadedKey == true` 時才進入「已上載到 iCloud」狀態；仍不代表對方 iPad 已下載。 | 單元測試以暫存資料夾與 `MockICloudContainerDriver` 驗證 `NSFileCoordinator` 寫入及 `isUploaded` 狀態保護。 |
| **附近裝置加密同步**（`NearbySync`） | 完整支援：透過 Wi-Fi / 點對點藍牙探索附近裝置，由使用者明確選擇目標後傳送。 | MultipeerConnectivity **僅能於實體機之間，或同一部 Mac 上同時開啟的多個模擬器之間**進行實際連線（且模擬器受 macOS 虛擬網卡與防火牆環境影響較大；GitHub Actions CI 無多機配對環境，改以 `LoopbackNearbyNetwork` 測試完整協議）。 |
| **離線／拒絕／中斷行為** | 離線、未授權區域網絡、拒絕邀請或中途斷線時，本機相片與原相保留不受影響，並明確列出失敗原因與失敗張數供局部重試。 | 與真機行為一致，透過單元測試覆蓋所有失敗、逾時與部分斷線重試路徑。 |

---

## 4. 私隱、安全與加密說明

1. **絕對隔離 Gemini API Key 與 Keychain**：
   - Gemini API Key 僅存於本機 Keychain（`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`、`kSecAttrSynchronizable = false`）。
   - `ePhotoFrame/Core/Sync/` 模組完全不會讀取 `APIKeyStore` 或 Keychain；`SyncPayload` 的 JSON 結構只包含相片中繼資料（`photo_id`、`version`、`variant`、`sha256`、`filename`、`sender_device_name`、`sent_at`），永遠不會經 iCloud 或附近裝置外洩金鑰。
2. **強制點對點 TLS 加密（`.required`）**：
   - `NearbySync` 建立 `MCSession` 時強制指定 `encryptionPreference: .required`，拒絕任何未加密連線。
3. **接收端明確確認與 60 秒邀請逾時**：
   - 相框端作為 Advertiser 收到附近裝置的連線請求時，不會自動接收任何檔案，而是將邀請放入 `pendingInvitation` 等候使用者於介面明確按「接受」或「拒絕」。
   - 若 60 秒內未獲確認，系統自動拒絕並清除邀請；一旦拒絕或逾時，傳送張數與資料量必為零。
4. **先傳 Manifest、逐張 `sendResource`、SHA-256 校驗與逐張 ACK**：
   - 傳送端先以可靠訊息送出 `SyncPayload` Manifest，再逐張透過 `sendResource` 傳送實際相片檔案並更新進度；ACK 逾時（預設 15 秒）於該檔案 `sendResource` 傳送完成後才開始計算，並預先緩衝在完成回呼前已到達的 ACK。
   - 接收端收到每張相片後，先計算檔案位元組的 SHA-256，與 Manifest 比對完全吻合並成功寫入 `LibraryStore` 後，才回傳對應該 `photo_id` 的正面 ACK。
   - 若檔案損毀（SHA-256 不符）、缺少 ACK 或中途斷線，接收端拒絕匯入損毀資料，傳送端絕不謊報成功，並將已成功確認與失敗待重試的項目分開列明。
5. **誠實呈現 iCloud 上載與裝置接收差異**：
   - iCloud Drive 屬於非同步檔案同步機制，即使 `NSMetadataUbiquitousItemIsUploadedKey` 已為 `true`，亦僅代表檔案已成功上傳至使用者的 iCloud 容器，**系統絕不會假稱 iPad 已經收到或顯示該相片**。

---

## 5. 附近傳送中斷續傳與本機修圖延續

- **續傳紀錄位置（相庫私有、不經 iCloud）**：`PendingSendStore`（[`ePhotoFrame/Core/Storage/PendingSendStore.swift`](../ePhotoFrame/Core/Storage/PendingSendStore.swift)）會將待傳送紀錄原子寫入本機相庫私有目錄下的 `pending-send.json`（預設相對目錄 `Application Support/ePhotoFrame/`），採用 `.atomic` 及 `.completeFileProtectionUntilFirstUserAuthentication` 檔案保護並設定 `isExcludedFromBackup = true`。紀錄僅留在本機相庫，**不經 iCloud Drive 同步、不納入裝置備份，亦不會複製大量相片檔案**；`PhotoStorage.cleanupUnreferencedFiles` 亦會保護續傳紀錄仍引用的原相與修圖檔。
- **紀錄內容與私隱隔離**：`PendingSendRecord` 依原次序儲存 `photo_id`（有序 `photoID`）、選定 `variant`（`original` 或 `processed`）、本機安全檔名與 SHA-256 指紋（選用修圖時同時保存原相與修圖的檔名、SHA-256 及可選 `processed_fingerprint`）、`byte_count`、`confirmed` 確認進度與無效原因。結構上**絕不包含** Gemini API Key、prompt、邀請授權或目標 peer 身分／名稱。
- **建立時機與逐張 ACK 即時持久化**：確認附近傳送目的地後、首次發出檔案前建立 `pending-send.json`（寫入失敗即中止而不發送，並拒絕在尚有未完成或損毀紀錄時無聲覆蓋）。傳送期間每收到目標 peer（須與該張綁定來源 peer 一致）回傳且 SHA-256 吻合的 `.photoConfirmed` 確認，即透過 `markConfirmed` **即時原子寫入進度**，不會等待整批結束，亦不以傳送 `progress` 代替接收端 ACK。全部確認後自動清除紀錄；中途斷線、失敗或結束 App 則保留未完成紀錄。
- **重開續傳須重新取得接受、只補未確認**：重開 App 或傳送畫面時若存在未完成紀錄，會顯示「繼續傳送 N 張」（呈現已確認與尚餘張數）；進入選擇附近裝置後**不沿用舊裝置或舊邀請授權**，必須重新點選裝置並由對方重新明確接受，僅沿用已保存的本機檔案補傳未確認部分（維持原本混合的原相／修圖選擇，繞過 Vision、AI 檢查、Key、同意畫面與 Gemini 呼叫）。
- **缺檔、檔案變更或紀錄損毀處理**：續傳前會在背景串流重新核對未確認檔案的 SHA-256。個別檔案遺失或內容變更時，不會以原相暗中取代已選修圖，亦不阻擋其餘有效相片，可逐項或批量選擇「改用原相」（僅當原相完整時）或「從續傳移除」（僅更新續傳紀錄，保留相庫檔案）。若 `pending-send.json` 本身損毀，系統會將其隔離備份為 `pending-send.corrupted.<timestamp>.json` 並顯示「無法續傳」提示，不會靜默開新批次。
- **放棄只清紀錄**：在續傳介面點按「放棄未完成的傳送」並二次確認後，只會清除本機的 `pending-send.json` 續傳紀錄，相庫內的原相、修圖及對方已收到的相片皆會保留。
- **無續傳紀錄時的「使用已有修圖」**：若本機沒有續傳紀錄（例如於支援續傳前中斷），只要已有儲存於本機的修圖檔，仍可在傳送流程選用「使用已有修圖」直接進入逐張比較並混合傳送原相與修圖版，無須 API Key 亦不呼叫 Gemini（介面會提示修圖可能來自早前設定，且不會杜撰舊版已確認張數）。
