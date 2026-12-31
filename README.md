# BandGPT Sync（iOS）— Stage 3 + 簡明天氣同步

獨立 iOS App，目標是不用 AstroBox：BLE 直連小米手環 10、推設定給
BandGPT 快應用（`com.mibandapp.bandgpt`）、代打 HTTPS。

**Stage 1 已實機成功**（2026-12-31，Band 10 E30B）：讀 AuthKey →
BLE 連手環 → FE95 V2 session → nonce/HMAC 握手成功 → 電量 94%。

**Stage 2 已實機成功**（2026-12-31）：手環 SF_PING、手機 SF_PONG，
QAIC 雙向通了。

**Stage 3（目前）代打 HTTPS**：在 App 填 baseUrl / model / API Key
（只存手機 Keychain，畫面與 log 只顯示 key 末 4 碼），手環 BandGPT
問問題送 SF_REQUEST 時手機自動代打 HTTPS、回 SF_RESPONSE（小回覆
plain body、大回覆 base64 chunks，手環端已支援重組）。App 裡填的
設定優先於手環送來的；手環還沒存設定時，先在手環打開 BandGPT，
再按「推 API 設定到手環 BandGPT」（BANDGPT_CONFIG，手動推、不自動
推，避免手環每次開啟被跳去配對頁）。SF_REQUEST 內含 Authorization，
其 payload 永不寫入 log 或畫面；回覆 body 會先 scrub 掉 key。
只服務 `com.mibandapp.bandgpt`，只允許 https、GET/POST。

**簡明天氣同步（0.4.1）**：同一支 App 加了簡明天氣
（`com.application.zaona.weather`，作者 zaona）同步，不用 AstroBox、
不用夸克手機端。協定讀自作者公開原始碼（zaona/simple-weather 手環端 +
zaona/simple-weather-astrobox-v2-plugin 同步器，皆 Apache-2.0，只取
wire format、未複製程式碼）：QAIC 20/4 啟動 → 送純文字 `start` →
手環回 `{"action":"ready"}` → 一則 QAIC 訊息送整包和風形狀 JSON
（`{code,locationId,updateTime,location,daily[],hourly[],alerts[]}`）。
官方同步器的 JSON 來自作者伺服器（host/key 編譯時注入、未公開），
這裡改用 Open-Meteo（免費免鑰匙）自己組同形狀：城市用選單（台灣
主要城市）或目前位置定位、不用打字，天數可選 3 / 5 / 7 天 daily
+ 最多 72 小時 hourly（選擇會記住），WMO 天氣碼對映和風 icon/text。`locationId` 用
`lat,lon`，手環自己的後端自動更新解不了這個 id，要更新就再按一次同步。
手環 10 在簡明天氣的高級功能黑名單（hourly/alerts 自動更新關閉），
stored hourly 仍會顯示。尚未實機驗證。

## 結構

- `BandGPTSync/BandGPTSyncApp.swift` — SwiftUI 單頁（狀態／電量／API 設定／診斷 log）
- `BandGPTSync/Band/WeatherSync.swift` — 簡明天氣：Open-Meteo 抓取＋和風形狀 JSON 組裝
- `BandGPTSync/Band/ApiProxy.swift` — Stage 3：API 設定（Keychain）＋ SF_REQUEST 代打 HTTPS、SF_RESPONSE 組裝、key scrub
- `BandGPTSync/Band/BandLink.swift` — 自寫最小 BLE 連結（掃描選裝置、
  session、握手、電量、ACK/NACK 重送、逾時）＋ Stage 2 QAIC 流程
- `BandGPTSync/Band/Qaic.swift` — type 20 編解碼（欄位事實來源見檔頭）
- `BandGPTSync/Band/MiProtocol.swift`、`KeyStore.swift` — 改編自
  [Freeband](https://github.com/cobanov/freeband)（MIT，見
  `LICENSE-Freeband.txt`）：frame/CRC、protobuf 讀寫、HKDF/HMAC/AES-CCM/CTR、
  從 Mi Fitness `VirtualDevice_registerList/manifest.sqlite` 讀
  `encryptKey`、Keychain 保管。未複製任何 AGPL 程式碼
  （AstroBox core／Gadgetbridge 只讀協定事實）。
- `project.yml` — XcodeGen（iOS 17.0，bundle `com.mibandapp.bandgptsync`，
  `bluetooth-central` 背景模式，單一 target、無需 entitlements 的功能）
- `.github/workflows/build-ipa.yml` — macOS runner 編 unsigned IPA

## 編 IPA（不用 Mac）

把本資料夾推到 GitHub repo（公開 repo 的 macOS runner 免費），
Actions 跑完下載 artifact `BandGPTSync-unsigned-ipa`。
本機有 Mac 也可：`brew install xcodegen && xcodegen generate` 後用 Xcode 開。

## 側載測試還缺什麼

1. **GitHub repo**：本資料夾尚未推上 GitHub（推之前先確認 repo 公開／私有；
   私有 repo 免費 macOS 分鐘約每月 193 分鐘）。
2. **簽名工具**：AltStore Classic（初次需電腦跑 AltServer，同 Wi-Fi 刷新）
   或 SideStore（初次需電腦，之後手機自己刷新，需 Wi-Fi＋loopback VPN）。
   免費 Apple ID 簽名 7 天到期、同時最多 3 個 App（安裝器佔 1 個）。
   iOS 17.7.2 需開 Developer Mode 並信任憑證。TrollStore 不支援 17.7.2。
3. **手機端準備**：確認「檔案 → 我的 iPhone → Mi Fitness」資料夾存在；
   測試時關 Mi Fitness 背景重新整理（不能同時佔通道）；
   **不要解除配對、不要重置手環**（AuthKey 會換）。
   切勿刪除 AstroBox 2.1（刪了在 17.7.2 裝不回）。
4. **實機驗證**：本專案在 Linux 上寫、未經編譯驗證；第一次 CI 可能要修
   Swift 編譯錯誤。握手在 M2459B1／韌體 3.2.8 上未驗（Freeband 本體已在
   這支手環連通，Stage 1 是驗我們自己的程式碼＋簽名路線）。

## 安全

- AuthKey 只在本機讀取、存 Keychain（device-only，不同步 iCloud），
  UI 只顯示末 4 碼，log 不含鑰匙內容。
- 不寫死任何 AuthKey／API 金鑰；API 設定由使用者在 App 填、只存 Keychain，log 不含金鑰內容。
