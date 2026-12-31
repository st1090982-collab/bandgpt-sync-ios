# BandGPT Sync（iOS）— Stage 2

獨立 iOS App，目標是不用 AstroBox：BLE 直連小米手環 10、推設定給
BandGPT 快應用（`com.mibandapp.bandgpt`）、代打 HTTPS。

**Stage 1 已實機成功**（2026-12-31，Band 10 E30B）：讀 AuthKey →
BLE 連手環 → FE95 V2 session → nonce/HMAC 握手成功 → 電量 94%。

**Stage 2（目前）QAIC 最小驗證**：握手後依序按「查 app 清單（學
sha）」→「啟動 BandGPT（20/4）」→「送 SF_HANDSHAKE（20/7+20/8）」，
成功 = 收到 `SF_HANDSHAKE_ACK`。送訊息前要在手環打開 BandGPT
（app 沒開訊息遺失，這是已知行為）。type 20 欄位級格式不在公開
文件裡，但公開欄位彙整（Freeband command map）＋ Gadgetbridge
PR #7204/#7250 對 Band 10 的觀察已拼出結構：payload field 22；
20/0 清單（package/fingerprint bytes/version/can_remove/name）；
basic_info={package, fingerprint bytes}；20/4 launch=22→6；
20/6 launched=22→5 basic_info（收到要回 20/7 status=1 開通道）；
20/7=22→8、20/8 手機→手環訊息=22→9、20/9 手環→手機訊息同結構。
App 依此實作並 dump 每一包 type 20 到診斷 log 供實機核對。

## 結構

- `BandGPTSync/BandGPTSyncApp.swift` — SwiftUI 單頁（狀態／電量／診斷 log）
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
- 不寫死任何 AuthKey／API 金鑰；API 金鑰同步是 Stage 3。
