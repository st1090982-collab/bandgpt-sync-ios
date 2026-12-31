import CoreBluetooth
import Foundation
import Security
import UIKit

/// Stage 1 link (find band, FE95 V2 session, authenticate, battery),
/// Stage 2 QAIC (SF JSON to BandGPT over Command type 20; see Qaic.swift
/// for the field layout), and Stage 3: SF_REQUEST is executed over HTTPS
/// by SfProxy and answered with SF_RESPONSE. SF_REQUEST carries an
/// Authorization header, so its payload is never logged or shown.
/// Protocol facts (FE95/005E/005F, session config, nonce/HMAC handshake,
/// AES-CTR channel payload [0x01, opcode]) follow the Freeband MIT
/// implementation; this file is written for BandGPTSync.
@MainActor
final class BandLink: NSObject, ObservableObject {
    enum Stage: String {
        case idle = "待命"
        case scanning = "尋找手環中"
        case choosing = "請選裝置"
        case connecting = "連線中"
        case session = "開啟通道中"
        case authenticating = "握手中"
        case authenticated = "握手成功"
        case failed = "失敗"
    }

    /// One nearby / already-connected FE95 device the user can pick from.
    struct Candidate: Identifiable {
        let id: UUID
        var name: String
        var rssi: Int?
        var connected: Bool
        var score: Int
        var hint: String
    }

    @Published var stage: Stage = .idle
    @Published var battery: Int?
    @Published var charging: Bool?
    @Published var bandName: String?
    @Published var candidates: [Candidate] = []
    @Published var log: [String] = []
    /// Stage 2 QAIC state, shown in the UI.
    @Published var qaicStatus = "尚未測試"
    @Published var qaicIdentifier: String?
    @Published var qaicLastReply: String?
    /// Stage 3 proxy state, shown in the UI.
    @Published var apiStatus = "尚未代打"
    /// 簡明天氣 sync state, shown in the UI.
    @Published var weatherStatus = "尚未同步"

    private static let fe95 = CBUUID(string: "FE95")
    private static let rxUUID = CBUUID(string: "005E") // notify
    private static let txUUID = CBUUID(string: "005F") // write

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var tx: CBCharacteristic?

    private var candidateKeys: [Data] = []
    private var keyIndex = 0
    private var phoneNonce = Data()
    private var keys: MiAuth.SessionKeys?
    private var seq: UInt8 = 0
    private var buffer: [UInt8] = []
    private var sentFrames: [UInt8: Data] = [:]
    private var writeQueue: [Data] = []
    private var timeoutTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var discovered: [UUID: CBPeripheral] = [:]
    private var qaicFingerprint: Data?
    private var qaicListWithPayload = false
    private var qaicTimeoutTask: Task<Void, Never>?
    private var qaicAwaitingAck = false
    private var proxyInFlight: Set<String> = []
    private var weatherFingerprint: Data?
    private var weatherReady = false
    private var weatherSyncing = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "com.mibandapp.bandgptsync.central"])
    }

    func note(_ text: String) {
        log.append(text)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    /// keys: candidate AuthKeys (Mi Fitness may keep an old binding's key too).
    func connect(candidateKeys: [Data]) {
        guard !candidateKeys.isEmpty else { note("沒有 AuthKey，先選 Mi Fitness 資料夾"); return }
        self.candidateKeys = candidateKeys
        keyIndex = 0
        battery = nil
        charging = nil
        bandName = nil
        peripheral = nil
        candidates = []
        discovered = [:]
        guard central.state == .poweredOn else {
            stage = .scanning
            note("等藍牙開啟…")
            return
        }
        beginSearch()
    }

    /// User tapped a device in the list.
    func select(_ id: UUID) {
        guard let p = discovered[id] else {
            note("✗ 選的裝置已不在清單，請重新掃描")
            return
        }
        guard !candidateKeys.isEmpty else { note("沒有 AuthKey，先選 Mi Fitness 資料夾或貼上"); return }
        keyIndex = 0
        battery = nil
        note("使用者選了：\(p.name ?? "?")")
        attach(p)
    }

    func rescan() {
        guard !candidateKeys.isEmpty else { note("沒有 AuthKey，先選 Mi Fitness 資料夾或貼上"); return }
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        keys = nil
        candidates = []
        discovered = [:]
        bandName = nil
        beginSearch()
    }

    func disconnect() {
        timeoutTask?.cancel()
        scanTask?.cancel()
        qaicTimeoutTask?.cancel()
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        central.stopScan()
        stage = .idle
        keys = nil
        note("已斷開")
    }

    // MARK: - Stage 2 QAIC

    private func qaicReady() -> Bool {
        guard stage == .authenticated, keys != nil else {
            note("QAIC：還沒握手成功，先掃描連手環到「握手成功」再測")
            qaicStatus = "未握手"
            return false
        }
        return true
    }

    /// Manual override is a hex fingerprint; empty = learned fingerprint
    /// (or none yet, in which case basic_info carries package only).
    private func resolveFingerprint(override: String) -> Data? {
        let manual = override.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty {
            if let data = Qaic.hexData(manual) {
                note("QAIC fingerprint 用手動填的 hex（\(data.count) bytes）")
                return data
            }
            note("手動 fingerprint 不是 hex，忽略")
        }
        if let qaicFingerprint {
            note("QAIC fingerprint 用學到的（\(qaicFingerprint.count) bytes，hex \(Qaic.hex(qaicFingerprint)))")
            return qaicFingerprint
        }
        note("QAIC 還沒學到 fingerprint，basic_info 只帶 package（先按「查 app 清單」）")
        return nil
    }

    /// 20/0 app list. First attempt sends no payload; pressing again sends
    /// an empty payload, since the request shape is undocumented.
    func qaicListApps() {
        guard qaicReady() else { return }
        qaicStatus = "查 app 清單中"
        note("→ QAIC 20/0 查 app 清單（\(qaicListWithPayload ? "帶空 payload" : "無 payload")）")
        sendCommand(Qaic.listCommand(withEmptyPayload: qaicListWithPayload), encrypted: true)
        qaicListWithPayload.toggle()
        armQaicTimeout("查清單 10 秒沒回 20/0。再按一次查清單（會換 payload 形式），並把 log 貼回來。")
    }

    /// 20/4 launch BandGPT on the band.
    func qaicLaunch(identifierOverride: String) {
        guard qaicReady() else { return }
        let fingerprint = resolveFingerprint(override: identifierOverride)
        qaicStatus = "啟動 BandGPT 中"
        note("→ QAIC 20/4 launch BandGPT")
        sendCommand(Qaic.launchCommand(fingerprint: fingerprint), encrypted: true)
        armQaicTimeout("launch 10 秒沒回 20/6。手環上 BandGPT 有跳出來嗎？沒有先查清單學 fingerprint，或手動在手環打開 BandGPT。")
    }

    /// The Stage 2 test: 20/7 companion-online, then 20/8 one SF_HANDSHAKE
    /// JSON; success = SF_HANDSHAKE_ACK back on 20/9. The app must be open
    /// on the band or the message is lost — documented behaviour.
    func qaicSendHandshake(identifierOverride: String) {
        guard qaicReady() else { return }
        let fingerprint = resolveFingerprint(override: identifierOverride)
        qaicStatus = "送 SF_HANDSHAKE 中"
        qaicAwaitingAck = true
        note("QAIC 測試開始。請先在手環打開 BandGPT，app 沒開訊息會遺失。")
        note("→ QAIC 20/7 companion 在線 status=1")
        sendCommand(Qaic.statusCommand(fingerprint: fingerprint, online: true), encrypted: true)
        let json = "{\"type\":\"SF_HANDSHAKE\",\"data\":{}}"
        note("→ QAIC 20/8 送 JSON：\(json)")
        sendCommand(Qaic.messageCommand(fingerprint: fingerprint, json: json), encrypted: true)
        armQaicTimeout("10 秒沒在 20/9 收到 SF_HANDSHAKE_ACK。可能：BandGPT 沒在手環打開、fingerprint 不對。把 log 貼回來（dump 會顯示手環回了什麼）。")
    }

    private func armQaicTimeout(_ message: String) {
        qaicTimeoutTask?.cancel()
        qaicTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.qaicAwaitingAck = false
            self.qaicStatus = "無回覆（看 log）"
            self.note("✗ QAIC \(message)")
        }
    }

    /// logText defaults to the JSON itself; anything carrying a key or a
    /// long body passes a redacted summary instead.
    private func qaicReply(json: String, why: String, logText: String? = nil) {
        note("→ QAIC 20/8 回覆（\(why)）：\(logText ?? json)")
        sendCommand(Qaic.messageCommand(fingerprint: qaicFingerprint, json: json), encrypted: true)
    }

    /// Push the user-filled API settings to BandGPT (BANDGPT_CONFIG).
    /// Manual only: the band jumps to its pairing page on config, so this
    /// must never fire automatically on launch. The key is not logged.
    func pushApiConfig() {
        guard qaicReady() else { return }
        let config = ApiConfigStore.load()
        guard config.isComplete else {
            note("✗ API 設定還沒填完整（baseUrl 要 https://、model、key 至少 8 碼），先在下方填好儲存")
            apiStatus = "API 設定未填完整"
            return
        }
        note("→ QAIC 20/7 companion 在線 status=1")
        sendCommand(Qaic.statusCommand(fingerprint: qaicFingerprint, online: true), encrypted: true)
        let payload: [String: Any] = [
            "type": "BANDGPT_CONFIG",
            "data": ["apiKey": config.apiKey, "baseUrl": config.baseUrl, "model": config.model],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            note("✗ BANDGPT_CONFIG 組裝失敗")
            return
        }
        qaicReply(json: json, why: "推 API 設定",
                  logText: "BANDGPT_CONFIG（baseUrl \(config.baseUrl)，model \(config.model)，key \(config.maskedKey)）")
        apiStatus = "已推設定到手環，等手環確認"
        note("請在手環打開 BandGPT 再推（app 沒開訊息會遺失）；成功手環會回 BANDGPT_CONFIG_ACK")
    }

    /// Stage 3: execute one SF_REQUEST over HTTPS and answer SF_RESPONSE.
    private func startProxy(text: String) {
        let id = SfProxy.requestId(of: text) ?? ""
        if !id.isEmpty && proxyInFlight.contains(id) {
            note("← SF_REQUEST id=\(id) 已在代打中，忽略重複")
            return
        }
        if !id.isEmpty { proxyInFlight.insert(id) }
        let config = ApiConfigStore.load()
        qaicStatus = "代打 HTTPS 中"
        apiStatus = config.isComplete
            ? "代打中（\(config.model)，key \(config.maskedKey)）"
            : "代打中（App 未填 API 設定，用手環送來的）"
        note("← \(SfProxy.summary(of: text))，開始代打")
        // Keep the process alive long enough to finish the HTTPS call
        // even if the user switches away from the app.
        var backgroundTask = UIBackgroundTaskIdentifier.invalid
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "BandGPTSyncProxy") {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
        Task { [weak self] in
            let outcome = await SfProxy.execute(text: text, config: config)
            guard let self else { return }
            for line in outcome.logs { self.note(line) }
            for (index, message) in outcome.messages.enumerated() {
                if index > 0 {
                    try? await Task.sleep(nanoseconds: 30_000_000)
                }
                self.qaicReply(json: message, why: "SF_RESPONSE",
                               logText: "SF_RESPONSE（\(message.utf8.count) bytes）")
            }
            if !id.isEmpty { self.proxyInFlight.remove(id) }
            self.qaicStatus = outcome.ok ? "✓ 代打完成，已回 SF_RESPONSE" : "代打結束：\(outcome.summary)"
            self.apiStatus = "上次代打：\(outcome.summary)"
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
    }

    private func learnFingerprint(package: String?, fingerprint: Data?, source: String) {
        guard let fingerprint, !fingerprint.isEmpty else { return }
        if package == Qaic.packageName, qaicFingerprint != fingerprint {
            qaicFingerprint = fingerprint
            qaicIdentifier = Qaic.hex(fingerprint)
            note("✓ 從\(source)學到 BandGPT fingerprint（\(fingerprint.count) bytes）：\(Qaic.hex(fingerprint))")
        }
        if package == WeatherSync.packageName, weatherFingerprint != fingerprint {
            weatherFingerprint = fingerprint
            note("✓ 從\(source)學到簡明天氣 fingerprint（\(fingerprint.count) bytes）")
        }
    }

    /// 簡明天氣 sync: fetch Open-Meteo, launch the band app, "start" →
    /// wait {"action":"ready"}, then one QAIC message with the whole
    /// QWeather-shaped JSON (see WeatherSync.swift for the format).
    func syncWeather(place: WeatherSync.Place, days: Int) {
        guard qaicReady() else { weatherStatus = "未握手"; return }
        guard !weatherSyncing else { note("簡明天氣同步已在進行中"); return }
        weatherSyncing = true
        weatherReady = false
        weatherStatus = "抓天氣中…"
        note("簡明天氣：抓「\(place.name)」\(days) 天天氣（Open-Meteo）")
        Task { [weak self] in
            guard let self else { return }
            defer { self.weatherSyncing = false }
            do {
                let result = try await WeatherSync.fetchPayload(place: place, days: days)
                self.note("✓ 天氣抓到：\(result.summary)")
                guard self.stage == .authenticated else {
                    self.weatherStatus = "已斷開，沒送出"
                    return
                }
                self.weatherStatus = "啟動簡明天氣中…"
                self.note("→ QAIC 20/4 launch 簡明天氣")
                self.sendCommand(Qaic.launchCommand(package: WeatherSync.packageName,
                                                    fingerprint: self.weatherFingerprint),
                                 encrypted: true)
                try? await Task.sleep(nanoseconds: 800_000_000)
                self.note("→ QAIC 20/7 companion 在線（簡明天氣）")
                self.sendCommand(Qaic.statusCommand(package: WeatherSync.packageName,
                                                    fingerprint: self.weatherFingerprint,
                                                    online: true),
                                 encrypted: true)
                // Official advanced-sync handshake: "start" up to 5 tries,
                // wait for {"action":"ready"}; no ready → send anyway
                // (app already open / non-advanced path).
                for attempt in 1...5 {
                    if self.weatherReady { break }
                    self.note("→ 簡明天氣握手 start（第 \(attempt)/5 次）")
                    self.sendCommand(Qaic.messageCommand(package: WeatherSync.packageName,
                                                         fingerprint: self.weatherFingerprint,
                                                         json: "start"),
                                     encrypted: true)
                    for _ in 0..<10 where !self.weatherReady {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
                self.note(self.weatherReady ? "✓ 簡明天氣回 ready" : "簡明天氣沒回 ready，直接送（app 已開著時官方也是直接送）")
                self.weatherStatus = "送天氣到手環中…"
                self.note("→ QAIC 20/8 送簡明天氣 JSON（\(result.json.utf8.count) bytes）")
                self.sendCommand(Qaic.messageCommand(package: WeatherSync.packageName,
                                                     fingerprint: self.weatherFingerprint,
                                                     json: result.json),
                                 encrypted: true)
                self.weatherStatus = "✓ 已送出，看手環簡明天氣"
                self.note("✓ 簡明天氣已送出：\(result.summary)。手環沒變的話，把 log 貼回來。")
            } catch {
                self.weatherStatus = "失敗：\(error.localizedDescription)"
                self.note("✗ 簡明天氣同步失敗：\(error.localizedDescription)")
            }
        }
    }

    /// Every type-20 packet: dump the field tree, parse per subtype, learn
    /// the fingerprint, auto-answer 20/6 with 20/7 online, act on SF JSON.
    private func handleQaic(subtype: UInt64, raw: Data) {
        // SF_REQUEST embeds an Authorization header: never dump it.
        if raw.range(of: Data("SF_REQUEST".utf8)) != nil {
            note("← QAIC 20/\(subtype)（SF_REQUEST，內容含金鑰不 dump）")
        } else {
            note("← QAIC 20/\(subtype) dump：\(Qaic.dump(raw))")
        }
        if let status = Qaic.responseStatus(raw) {
            note("  回應 status(field100)=\(status)\(status == 0 ? "（成功）" : "")")
        }
        switch subtype {
        case Qaic.Layout.listSubtype:
            let apps = Qaic.parseAppList(raw)
            if apps.isEmpty {
                note("  20/0 清單解析到 0 個 app（看 dump 欄位）")
            }
            for app in apps {
                note("  app：\(app.package) name=\(app.name ?? "?") ver=\(app.versionCode.map(String.init) ?? "?") fp=\(app.fingerprint.map { Qaic.hex($0) } ?? "無")")
                learnFingerprint(package: app.package, fingerprint: app.fingerprint, source: "20/0 清單")
            }
            if apps.contains(where: { $0.package == Qaic.packageName }) {
                qaicTimeoutTask?.cancel()
                qaicStatus = "清單裡找到 BandGPT，sha 已學到"
            } else if !apps.isEmpty {
                qaicStatus = "清單沒有 BandGPT（手環裝了嗎？）"
            }
        case Qaic.Layout.launchedSubtype:
            if let launched = Qaic.parseLaunched(raw) {
                note("  20/6 launched：package=\(launched.package ?? "?") fp=\(launched.fingerprint.map { Qaic.hex($0) } ?? "無")")
                learnFingerprint(package: launched.package, fingerprint: launched.fingerprint, source: "20/6")
                if launched.package == Qaic.packageName {
                    note("→ QAIC 20/7 回 companion 在線 status=1（開通道）")
                    sendCommand(Qaic.statusCommand(fingerprint: qaicFingerprint, online: true), encrypted: true)
                    qaicTimeoutTask?.cancel()
                    qaicStatus = "BandGPT 已啟動，已回 20/7 在線"
                }
                if launched.package == WeatherSync.packageName {
                    note("→ QAIC 20/7 回 companion 在線 status=1（簡明天氣）")
                    sendCommand(Qaic.statusCommand(package: WeatherSync.packageName,
                                                   fingerprint: weatherFingerprint,
                                                   online: true),
                                encrypted: true)
                }
            }
        case Qaic.Layout.incomingMessageSubtype, Qaic.Layout.messageSubtype:
            if let message = Qaic.parseMessage(raw) {
                let content = message.content ?? ""
                if content.contains("SF_REQUEST") {
                    note("  20/\(subtype) 訊息：package=\(message.package ?? "?") \(SfProxy.summary(of: content))")
                } else {
                    note("  20/\(subtype) 訊息：package=\(message.package ?? "?") content=\(String(content.prefix(200)))")
                }
                learnFingerprint(package: message.package, fingerprint: message.fingerprint, source: "20/\(subtype)")
                if message.package == WeatherSync.packageName {
                    if content.contains("\"ready\"") {
                        weatherReady = true
                        note("✓ 簡明天氣 ready")
                    } else {
                        note("← 簡明天氣訊息：\(String(content.prefix(200)))")
                    }
                } else if let package = message.package, package != Qaic.packageName {
                    // Only BandGPT is served by the HTTPS proxy; other
                    // quick apps keep their own companion.
                    note("  不是 BandGPT（\(package)），忽略")
                } else if message.content != nil {
                    handleSfJson(content)
                }
            } else {
                note("  20/\(subtype) 訊息解析失敗（看 dump）")
                for entry in Qaic.strings(in: raw) where !entry.text.contains("SF_REQUEST") {
                    note("  字串[\(entry.path)] \(String(entry.text.prefix(200)))")
                    handleSfJson(entry.text)
                }
            }
        default:
            for entry in Qaic.strings(in: raw) where !entry.text.contains("SF_REQUEST") {
                note("  字串[\(entry.path)] \(String(entry.text.prefix(200)))")
            }
        }
    }

    private func handleSfJson(_ text: String) {
        guard let sf = Qaic.sfType(in: text) else { return }
        // Never surface an SF_REQUEST payload: it carries the API key.
        qaicLastReply = sf == "SF_REQUEST" ? SfProxy.summary(of: text) : String(text.prefix(200))
        switch sf {
        case "SF_HANDSHAKE_ACK":
            qaicTimeoutTask?.cancel()
            qaicAwaitingAck = false
            qaicStatus = "✓ BandGPT 回 ACK，QAIC 通了"
            note("✓✓ Stage 2 成功：收到 SF_HANDSHAKE_ACK，JSON 有送進 BandGPT 並收到回覆")
        case "SF_HANDSHAKE":
            qaicTimeoutTask?.cancel()
            qaicStatus = "✓ BandGPT 主動握手，已回 ACK"
            note("✓ 收到 BandGPT 的 SF_HANDSHAKE（手環→手機方向通），回 ACK")
            qaicReply(json: "{\"type\":\"SF_HANDSHAKE_ACK\",\"status\":\"OK\",\"data\":{}}", why: "回 SF_HANDSHAKE")
        case "SF_PING":
            note("← SF_PING，回 SF_PONG")
            qaicReply(json: "{\"type\":\"SF_PONG\",\"status\":\"OK\",\"data\":{}}", why: "回 SF_PING")
        case "SF_REQUEST":
            startProxy(text: text)
        case "BANDGPT_CONFIG_ACK":
            let ok = text.contains("\"OK\"")
            qaicStatus = ok ? "✓ 手環已存 API 設定" : "手環拒絕 API 設定（看 log）"
            apiStatus = ok ? "設定已同步到手環" : "設定同步失敗"
            note(ok ? "✓ 收到 BANDGPT_CONFIG_ACK OK，手環已存設定" : "✗ 收到 BANDGPT_CONFIG_ACK ERROR：\(String(text.prefix(200)))")
        default:
            note("← 收到 \(sf)")
        }
    }

    /// Rank by name: the user's band is a Band 10. An old Band 9 Active may
    /// still be system-connected and used to win just by being `.first` in
    /// retrieveConnectedPeripherals — never auto-connect that again.
    private static func score(name: String, connected: Bool) -> (Int, String) {
        let n = name.lowercased()
        var score = 0
        var hint = "附近裝置"
        if n.contains("band 10") || n.contains("手環 10") || n.contains("手環10") {
            score = 100
            hint = "Band 10（建議）"
        } else if n.contains("band 9 active") {
            score = -50
            hint = "舊裝置 9 Active，不自動連"
        } else if n.contains("band 9") || n.contains("手環 9") || n.contains("手環9") {
            score = 10
            hint = "Band 9"
        } else if n.contains("band") || n.contains("手環") {
            score = 30
            hint = "小米手環（型號不明）"
        }
        if connected {
            score += 5
            hint += "・已連線"
        }
        return (score, hint)
    }

    private func upsert(_ p: CBPeripheral, rssi: Int?, connected: Bool) {
        let name = p.name ?? "（無名稱）"
        let (score, hint) = Self.score(name: name, connected: connected)
        discovered[p.identifier] = p
        if let i = candidates.firstIndex(where: { $0.id == p.identifier }) {
            candidates[i].name = name
            if let rssi { candidates[i].rssi = rssi }
            candidates[i].connected = candidates[i].connected || connected
            candidates[i].score = score
            candidates[i].hint = hint
        } else {
            candidates.append(Candidate(id: p.identifier, name: name, rssi: rssi,
                                        connected: connected, score: score, hint: hint))
        }
        candidates.sort { ($0.score, $0.rssi ?? -999) > ($1.score, $1.rssi ?? -999) }
    }

    private func beginSearch() {
        stage = .scanning
        // Scan nearby FE95 devices and list them for the user to tap.
        // Already-connected devices don't advertise, so they are added to
        // the same list (marked 已連線) — listed only, never auto-connected.
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.fe95])
        for p in connected {
            upsert(p, rssi: nil, connected: true)
            note("已連線裝置（只列出，不自動連）：\(p.name ?? "?")")
        }
        if connected.isEmpty {
            note("沒有已連線的 FE95 裝置（手環連著 iPhone 時不廣播，請確認 Mi Fitness 已關背景）")
        }
        note("掃描附近藍牙裝置 6 秒，清單即時更新，可直接點選…")
        central.scanForPeripherals(withServices: [Self.fe95],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let self, self.stage == .scanning else { return }
            self.decide()
        }
    }

    private func decide() {
        central.stopScan()
        guard !candidates.isEmpty else {
            fail("掃描逾時：附近找不到 FE95 裝置（手環可能被 Mi Fitness 佔著，或藍牙沒開）")
            return
        }
        note("裝置清單（依優先序）：")
        for c in candidates {
            note("・\(c.name)［\(c.hint)\(c.rssi.map { "，訊號 \($0)" } ?? "")］")
        }
        // Never auto-connect — not even a Band 10, and never an old record
        // like Band 9 Active. The user taps the device in the list.
        stage = .choosing
        if candidates.contains(where: { $0.score >= 100 }) {
            note("找到 Band 10，請在下方清單點它連線（不會自動連）。")
        } else {
            note("清單裡沒有 Band 10。請點選你的手環，或靠近手環後按重新掃描。")
        }
    }

    private func attach(_ p: CBPeripheral) {
        scanTask?.cancel()
        central.stopScan()
        peripheral = p
        bandName = p.name
        p.delegate = self
        stage = .connecting
        note("連線中：\(p.name ?? "?")")
        central.connect(p, options: nil)
        armTimeout(15, "連線逾時（裝置沒回應，可能被 Mi Fitness 佔著）")
    }

    private func armTimeout(_ seconds: Double, _ message: String) {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.stage != .authenticated else { return }
            self.fail(message)
        }
    }

    private func fail(_ message: String) {
        note("✗ 失敗（裝置：\(bandName ?? "未選")，階段：\(stage.rawValue)）：\(message)")
        if !candidates.isEmpty {
            note("清單還在，可直接點另一台重試，或按重新掃描。")
        }
        stage = .failed
        timeoutTask?.cancel()
        scanTask?.cancel()
        central.stopScan()
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
    }

    // MARK: - Session / auth

    private func startSession() {
        stage = .session
        seq = 0
        buffer = []
        sentFrames = [:]
        keys = nil
        phoneNonce = Data()
        note("→ SessionConfig")
        send(MiFrame.encode(kind: MiFrame.kindSessionConfig, seq: 0, payload: MiFrame.startSessionPayload))
        armTimeout(10, "通道無回應（Mi Fitness 可能佔著通道）")
    }

    private func startAuth() {
        stage = .authenticating
        var nonce = Data(count: 16)
        _ = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        phoneNonce = nonce
        note("→ 握手 1/2（第 \(keyIndex + 1)/\(candidateKeys.count) 把鑰匙）")
        sendCommand(MiAuth.nonceCommand(phoneNonce: nonce), encrypted: false)
        armTimeout(10, "握手無回應")
    }

    private func handle(_ command: PBMessage, raw: Data) {
        let type = command.varints[1] ?? 0
        let subtype = command.varints[2] ?? 0
        if type == 20 {
            handleQaic(subtype: subtype, raw: raw)
            return
        }
        switch (type, subtype) {
        case (MiAuth.commandTypeAuth, MiAuth.subtypeNonce):
            guard let verify = command.message(3)?.message(31),
                  let watchNonce = verify.blobs[1], let watchHmac = verify.blobs[2] else {
                fail("手環拒絕握手（Mi Fitness 佔著通道，或連錯裝置——你的手環是 Band 10）")
                return
            }
            guard keyIndex < candidateKeys.count,
                  let result = MiAuth.confirmCommand(authKey: candidateKeys[keyIndex],
                                                     phoneNonce: phoneNonce,
                                                     watchNonce: watchNonce,
                                                     watchHmac: watchHmac,
                                                     deviceName: "BandGPTSync") else {
                if keyIndex + 1 < candidateKeys.count {
                    keyIndex += 1
                    note("這把鑰匙不對，換下一把")
                    startAuth()
                } else {
                    fail("AuthKey 與這台裝置不配對（連錯裝置的可能性高——請選 Band 10；不要解除配對）")
                }
                return
            }
            keys = result.keys
            note("→ 握手 2/2")
            sendCommand(result.command, encrypted: false)

        case (MiAuth.commandTypeAuth, MiAuth.subtypeAuth):
            stage = .authenticated
            timeoutTask?.cancel()
            note("✓ 握手成功，讀電量")
            note("自動查 app 清單學 BandGPT fingerprint；之後在手環打開 BandGPT 問問題，SF_REQUEST 會自動代打")
            sendCommand(MiAuth.batteryCommand(), encrypted: true)
            qaicListApps()

        case (2, 1):
            if let level = MiAuth.batteryLevel(command) {
                battery = Int(level)
                charging = MiAuth.batteryCharging(command)
                note("✓ 電量 \(level)%\(charging == true ? "（充電中）" : "")")
            }
        default:
            note("← \(type)/\(subtype)（不處理）")
        }
    }

    // MARK: - Framing

    private func sendCommand(_ protobuf: Data, encrypted: Bool) {
        var body = protobuf
        if encrypted, let keys { body = MiCrypto.ctr(key: keys.encryptionKey, protobuf) }
        let payload = Data([0x01, encrypted ? 0x02 : 0x01]) + body
        let frame = MiFrame.encode(kind: MiFrame.kindData, seq: seq, payload: payload)
        sentFrames[seq] = frame
        seq &+= 1
        send(frame)
    }

    private func send(_ frame: Data) {
        guard let peripheral, tx != nil else { return }
        let size = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
        var offset = 0
        while offset < frame.count {
            writeQueue.append(frame.subdata(in: offset..<min(offset + size, frame.count)))
            offset += size
        }
        pump()
    }

    private func pump() {
        guard let peripheral, let tx else { return }
        while !writeQueue.isEmpty, peripheral.canSendWriteWithoutResponse {
            peripheral.writeValue(writeQueue.removeFirst(), for: tx, type: .withoutResponse)
        }
    }

    private func receive(_ chunk: Data) {
        buffer.append(contentsOf: chunk)
        for packet in MiFrame.drain(&buffer) {
            switch packet.kind {
            case MiFrame.kindSessionConfig:
                if phoneNonce.isEmpty { startAuth() }
            case MiFrame.kindData:
                send(MiFrame.encode(kind: MiFrame.kindAck, seq: packet.seq, payload: Data()))
                decode(packet)
            case MiFrame.kindNack:
                for s in MiFrame.resendSeqs(next: seq, nack: packet.seq) {
                    if let frame = sentFrames[s] { send(frame) }
                }
            default:
                break
            }
        }
    }

    private func decode(_ packet: MiFrame.Packet) {
        guard packet.payload.count >= 2 else { return }
        let channel = packet.payload[0] & 0x0F
        let opcode = packet.payload[1]
        var body = Data(packet.payload.dropFirst(2))
        if opcode == 2 {
            guard let keys else { return }
            body = MiCrypto.ctr(key: keys.decryptionKey, body)
        }
        guard channel == 1, let command = PBMessage(body) else { return }
        handle(command, raw: body)
    }
}

extension BandLink: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn, self.stage == .scanning, self.peripheral == nil {
                self.beginSearch()
            } else if central.state != .poweredOn {
                self.note("藍牙狀態：\(central.state.rawValue)")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        Task { @MainActor in self.note("背景還原") }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in
            guard self.stage == .scanning else { return }
            let isNew = self.discovered[peripheral.identifier] == nil
            self.upsert(peripheral, rssi: RSSI.intValue, connected: false)
            if isNew {
                self.note("掃到：\(peripheral.name ?? "?")（訊號 \(RSSI.intValue)）")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.note("已連線，找 FE95")
            peripheral.discoverServices([Self.fe95])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            let detail = error.map { "\($0.localizedDescription)（\(($0 as NSError).domain) \(($0 as NSError).code)）" } ?? "無錯誤訊息"
            self.fail("連線失敗：\(detail)")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            guard self.stage != .idle else { return }
            let detail = error.map { "：\($0.localizedDescription)（\(($0 as NSError).domain) \(($0 as NSError).code)）" } ?? "（正常斷開）"
            self.note("已斷線：\(peripheral.name ?? "?")\(detail)")
            if self.stage != .authenticated, self.stage != .choosing, self.stage != .scanning {
                if self.stage != .failed {
                    self.note("✗ 握手完成前斷線（裝置：\(peripheral.name ?? "?")）。常見原因：連錯裝置、Mi Fitness 搶回通道、距離太遠。")
                }
                self.stage = .failed
            }
            self.keys = nil
        }
    }
}

extension BandLink: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.fe95 }) else {
                self.fail("找不到 FE95 通道")
                return
            }
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            let found = service.characteristics ?? []
            // Evidence conflict on 005E/005F direction: trust runtime properties.
            self.rx = found.first { $0.uuid == Self.rxUUID && $0.properties.contains(.notify) }
                ?? found.first { $0.uuid == Self.rxUUID }
            self.tx = found.first { $0.uuid == Self.txUUID && ($0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write)) }
                ?? found.first { $0.uuid == Self.txUUID }
            guard let rx = self.rx, self.tx != nil else {
                self.fail("FE95 缺 005E/005F（有：\(found.map { $0.uuid.uuidString }.joined(separator: ","))）")
                return
            }
            peripheral.setNotifyValue(true, for: rx)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            guard characteristic.uuid == Self.rxUUID else { return }
            if let error {
                self.fail("訂閱失敗：\(error.localizedDescription)")
            } else if characteristic.isNotifying, self.keys == nil, self.phoneNonce.isEmpty {
                self.startSession()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.rxUUID, let value = characteristic.value else { return }
        Task { @MainActor in self.receive(value) }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        Task { @MainActor in self.pump() }
    }
}
