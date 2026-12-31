import CoreLocation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct BandGPTSyncApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// UIKit document picker instead of SwiftUI's fileImporter: on iOS 17 the
/// fileImporter completion could silently never fire when attached inside a
/// List, which looked like "tapping Open does nothing" and produced no log.
/// The delegate always reports pick / cancel, and we log both.
struct FolderPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = false
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            } else {
                onCancel()
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

struct ContentView: View {
    @StateObject private var link = BandLink()
    @State private var keys: [BandKey] = []
    @State private var pickingFolder = false
    @State private var loadingKeys = false
    @State private var message: String?
    @State private var diagLog: [String] = []
    @State private var manualKey = ""
    @State private var qaicIdentifierOverride = ""
    @State private var apiBaseUrl = ""
    @State private var apiModel = ""
    @State private var apiKeyInput = ""
    @State private var savedApi = ApiConfig(baseUrl: "", model: "", apiKey: "")
    @StateObject private var weatherLocation = WeatherLocationProvider()
    @State private var weatherPlaceID = UserDefaults.standard.string(forKey: "weatherPlaceID") ?? "taipei"
    @State private var weatherDays: Int = {
        let stored = UserDefaults.standard.integer(forKey: "weatherDays")
        return WeatherSync.dayOptions.contains(stored) ? stored : 7
    }()

    /// The place sync will use: current location when picked (once a fix
    /// exists), otherwise the picked preset city. No typing anywhere.
    private var weatherPlace: WeatherSync.Place? {
        if weatherPlaceID == "current" { return weatherLocation.place }
        return WeatherSync.Place.presets.first { $0.id == weatherPlaceID }
            ?? WeatherSync.Place.presets.first
    }

    private static let vaultBandID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private func log(_ text: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        diagLog.append("[\(stamp)] \(text)")
        if diagLog.count > 200 { diagLog.removeFirst(diagLog.count - 200) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Stage 1+2+3 驗證") {
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")
                    LabeledContent("狀態", value: link.stage.rawValue)
                    if let name = link.bandName { LabeledContent("手環", value: name) }
                    if let battery = link.battery {
                        LabeledContent("電量", value: "\(battery)%\(link.charging == true ? "（充電中）" : "")")
                    }
                    LabeledContent("AuthKey", value: keys.isEmpty ? "未讀取" : "\(keys.count) 把（只顯示末 4 碼）")
                    ForEach(keys, id: \.hex) { key in
                        Text("\(key.name)  \(key.masked)").font(.footnote.monospaced())
                    }
                }
                Section {
                    Button(loadingKeys ? "讀取中…" : "選 Mi Fitness 資料夾讀 AuthKey") {
                        log("按下選資料夾，開啟檔案選擇器")
                        pickingFolder = true
                    }
                    .disabled(loadingKeys)
                    Button("掃描附近藍牙裝置") {
                        log("按下掃描（\(keys.count) 把候選鑰匙），掃完點清單裡的手環連線")
                        link.connect(candidateKeys: keys.map(\.data))
                    }
                    .disabled(keys.isEmpty)
                    if !link.candidates.isEmpty {
                        Button("重新掃描裝置") {
                            log("按下重新掃描")
                            link.rescan()
                        }
                    }
                    Button("斷開", role: .destructive) { link.disconnect() }
                } footer: {
                    Text("按掃描後會列出附近藍牙裝置（已連線的也會列出），點你的手環才連線，不會自動連舊紀錄。選資料夾時，進到「小米運動健康」資料夾後按右上角「打開」即可。先關 Mi Fitness 背景重新整理，不要解除配對、不要重置手環。AuthKey 只存這支手機的 Keychain，不上傳。")
                }
                if !link.candidates.isEmpty {
                    Section {
                        ForEach(link.candidates) { candidate in
                            Button {
                                log("點選裝置：\(candidate.name)")
                                link.select(candidate.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(candidate.name)
                                            .foregroundStyle(.primary)
                                        Text(candidate.hint + (candidate.rssi.map { "・訊號 \($0)" } ?? ""))
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if link.bandName == candidate.name,
                                       link.stage == .authenticated || link.stage == .connecting {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("附近裝置（點選連線）")
                    } footer: {
                        Text("你的手環是 Band 10，優先選標示「Band 10（建議）」的那台。")
                    }
                }
                Section {
                    LabeledContent("QAIC 狀態", value: link.qaicStatus)
                    LabeledContent("BandGPT sha", value: link.qaicIdentifier ?? "尚未學到")
                    if let reply = link.qaicLastReply {
                        Text("最後回覆：\(reply)").font(.footnote.monospaced())
                    }
                    TextField("手動 fingerprint hex（留空自動學）", text: $qaicIdentifierOverride)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    Button("1. 查 app 清單（學 sha）") {
                        log("按下查 app 清單")
                        link.qaicListApps()
                    }
                    .disabled(link.stage != .authenticated)
                    Button("2. 啟動手環上的 BandGPT（20/4）") {
                        log("按下啟動 BandGPT")
                        link.qaicLaunch(identifierOverride: qaicIdentifierOverride)
                    }
                    .disabled(link.stage != .authenticated)
                    Button("3. 送 SF_HANDSHAKE 給 BandGPT（20/7+20/8）") {
                        log("按下送 SF_HANDSHAKE")
                        link.qaicSendHandshake(identifierOverride: qaicIdentifierOverride)
                    }
                    .disabled(link.stage != .authenticated)
                } header: {
                    Text("Stage 2 QAIC 驗證")
                } footer: {
                    Text("握手成功會自動查清單學 fingerprint。送訊息前請在手環打開 BandGPT（app 沒開訊息會遺失）；BandGPT 一打開手環會送 20/6，App 會自動回 20/7 在線。成功 = 收到 SF_HANDSHAKE_ACK。log 會 dump 每一包 type 20，複製 log 貼回來。")
                }
                Section {
                    LabeledContent("代打狀態", value: link.apiStatus)
                    LabeledContent("已存 API Key", value: savedApi.maskedKey)
                    TextField("Base URL（https://…/v1）", text: $apiBaseUrl)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.URL)
                    TextField("Model（例如 gpt-4o-mini）", text: $apiModel)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    SecureField("API Key（留空 = 不換已存的）", text: $apiKeyInput)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    Button("儲存 API 設定（存 Keychain）") { saveApiConfig() }
                    Button("推 API 設定到手環 BandGPT") {
                        log("按下推 API 設定到手環")
                        link.pushApiConfig()
                    }
                    .disabled(link.stage != .authenticated)
                } header: {
                    Text("Stage 3 API 設定與代打")
                } footer: {
                    Text("填好儲存後，手環 BandGPT 問問題時手機會自動代打 HTTPS 並回答案，不用 AstroBox。baseUrl / model / key 只存這支手機的 Keychain，畫面與 log 只顯示 key 末 4 碼。手環還沒存設定時，先在手環打開 BandGPT，再按「推 API 設定到手環」。")
                }
                Section {
                    LabeledContent("同步狀態", value: link.weatherStatus)
                    Picker("城市", selection: $weatherPlaceID) {
                        Text("目前位置（定位）").tag("current")
                        ForEach(WeatherSync.Place.presets) { place in
                            Text(place.name).tag(place.id)
                        }
                    }
                    .onChange(of: weatherPlaceID) { _, newValue in
                        UserDefaults.standard.set(newValue, forKey: "weatherPlaceID")
                        if newValue == "current" { weatherLocation.request() }
                    }
                    Button("用目前位置") {
                        weatherPlaceID = "current"
                        UserDefaults.standard.set("current", forKey: "weatherPlaceID")
                        log("按下用目前位置抓天氣")
                        weatherLocation.request()
                    }
                    LabeledContent("定位", value: weatherLocation.status)
                    Picker("天數", selection: $weatherDays) {
                        ForEach(WeatherSync.dayOptions, id: \.self) { days in
                            Text("\(days) 天").tag(days)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: weatherDays) { _, newValue in
                        UserDefaults.standard.set(newValue, forKey: "weatherDays")
                    }
                    Button("同步天氣到手環簡明天氣") {
                        guard let place = weatherPlace else { return }
                        log("按下同步簡明天氣：\(place.name)，\(weatherDays) 天")
                        link.syncWeather(place: place, days: weatherDays)
                    }
                    .disabled(link.stage != .authenticated || weatherPlace == nil)
                } header: {
                    Text("簡明天氣同步")
                } footer: {
                    Text("不用打字：城市用選單或目前位置，天數選 3 / 5 / 7 天。手機抓 Open-Meteo 天氣（免費免鑰匙），直接推給手環上的簡明天氣。先連手環到握手成功，再按同步；手環會自動跳出簡明天氣並更新。選「目前位置」第一次會問定位權限，只用來抓當地天氣。")
                }
                Section {
                    TextField("貼上 AuthKey（32 個十六進位字元）", text: $manualKey)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    Button("使用貼上的 AuthKey") { useManualKey() }
                        .disabled(manualKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("手動貼上 AuthKey")
                } footer: {
                    Text("選不到資料夾時用這個。貼上後只存 Keychain、畫面只顯示末 4 碼，log 不會記錄完整值。")
                }
                if let message {
                    Section("訊息") { Text(message).font(.footnote) }
                }
                Section("診斷 log") {
                    if diagLog.isEmpty && link.log.isEmpty {
                        Text("尚無 log。按上方任一按鈕後，這裡會顯示每一步與錯誤。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(diagLog.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.footnote.monospaced())
                    }
                    ForEach(Array(link.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.footnote.monospaced())
                    }
                    if !diagLog.isEmpty || !link.log.isEmpty {
                        Button("複製診斷 log") {
                            UIPasteboard.general.string = (diagLog + link.log).joined(separator: "\n")
                            log("已複製診斷 log（不含完整 AuthKey）")
                        }
                    }
                }
            }
            .navigationTitle("BandGPT Sync")
            .sheet(isPresented: $pickingFolder) {
                FolderPicker(
                    onPick: { url in
                        pickingFolder = false
                        log("已選資料夾：\(url.lastPathComponent)")
                        loadKeys(from: url)
                    },
                    onCancel: {
                        pickingFolder = false
                        log("取消選資料夾（沒有選到任何資料夾）")
                    }
                )
                .ignoresSafeArea()
            }
            .onAppear {
                savedApi = ApiConfigStore.load()
                if apiBaseUrl.isEmpty { apiBaseUrl = savedApi.baseUrl }
                if apiModel.isEmpty { apiModel = savedApi.model }
                let stored = Vault.bandKeys(Self.vaultBandID)
                if keys.isEmpty, !stored.isEmpty {
                    keys = stored.map { BandKey(hex: $0) }
                    log("從 Keychain 載入 \(stored.count) 把已存鑰匙")
                }
            }
        }
    }

    private func saveApiConfig() {
        let base = apiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = apiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard base.lowercased().hasPrefix("https://") else {
            message = "Base URL 要以 https:// 開頭。"
            log("API 設定未儲存：baseUrl 不是 https://")
            return
        }
        guard !model.isEmpty else {
            message = "Model 不能空白。"
            log("API 設定未儲存：model 空白")
            return
        }
        let newKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newKey.isEmpty || savedApi.apiKey.count >= 8 else {
            message = "還沒填 API Key（至少 8 碼）。"
            log("API 設定未儲存：沒有 key")
            return
        }
        guard newKey.isEmpty || newKey.count >= 8 else {
            message = "API Key 太短（至少 8 碼），沒有儲存。"
            log("API 設定未儲存：key 太短")
            return
        }
        savedApi = ApiConfigStore.save(baseUrl: base, model: model, newKey: newKey)
        apiBaseUrl = savedApi.baseUrl
        apiModel = savedApi.model
        apiKeyInput = ""
        message = "API 設定已存 Keychain（key \(savedApi.maskedKey)）。"
        log("API 設定已存 Keychain：baseUrl \(savedApi.baseUrl)，model \(savedApi.model)，key \(savedApi.maskedKey)")
    }

    private func useManualKey() {
        let cleaned = manualKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        let hex = cleaned.hasPrefix("0x") ? String(cleaned.dropFirst(2)) : cleaned
        guard hex.count == 32, hex.allSatisfy(\.isHexDigit) else {
            message = "AuthKey 格式不對：需要 32 個十六進位字元（0-9、a-f），目前 \(hex.count) 個字元。"
            log("手動 AuthKey 格式錯誤（長度 \(hex.count)），未儲存")
            return
        }
        let key = BandKey(name: "手動貼上", mac: nil, hex: hex)
        keys = [key]
        Vault.setBandKeys([hex], for: Self.vaultBandID)
        manualKey = ""
        message = "已儲存貼上的 AuthKey（\(key.masked)）。"
        log("手動 AuthKey 已存 Keychain：\(key.masked)")
    }

    private func loadKeys(from url: URL) {
        loadingKeys = true
        message = "讀取中…"
        log("開始讀取（背景執行，不卡畫面）")
        Task {
            do {
                let found = try await Task.detached(priority: .userInitiated) {
                    try KeyLoader.load(from: url) { note in
                        Task { @MainActor in log(note) }
                    }
                }.value
                keys = found
                Vault.setBandKeys(found.map(\.hex), for: Self.vaultBandID)
                message = "讀到 \(found.count) 把鑰匙，已存 Keychain。"
                log("成功：讀到 \(found.count) 把鑰匙，已存 Keychain")
            } catch {
                let nsError = error as NSError
                message = "讀取失敗：\(error.localizedDescription)"
                log("失敗：\(error.localizedDescription)（\(nsError.domain) \(nsError.code)）")
            }
            loadingKeys = false
        }
    }
}

/// One-shot current-location provider for weather sync: asks permission,
/// takes one fix, reverse-geocodes a display name (zh_TW), remembers the
/// last fix so re-syncs work without re-locating. Coordinates stay on
/// this phone; only the weather payload goes to the band.
final class WeatherLocationProvider: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var place: WeatherSync.Place?
    @Published var status = "尚未定位"

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "weatherLat") != nil {
            place = WeatherSync.Place(
                id: "current",
                name: defaults.string(forKey: "weatherPlaceName") ?? "目前位置",
                latitude: defaults.double(forKey: "weatherLat"),
                longitude: defaults.double(forKey: "weatherLon"),
                timezone: TimeZone.current.identifier)
            status = "上次位置：\(place?.name ?? "目前位置")"
        }
    }

    func request() {
        switch manager.authorizationStatus {
        case .notDetermined:
            status = "等定位權限…"
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            status = "定位中…"
            manager.requestLocation()
        case .denied, .restricted:
            status = "定位被拒，請到設定開啟，或改選城市"
        @unknown default:
            status = "定位狀態未知，改選城市也可以"
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse
            || manager.authorizationStatus == .authorizedAlways {
            status = "定位中…"
            manager.requestLocation()
        } else if manager.authorizationStatus == .denied
            || manager.authorizationStatus == .restricted {
            status = "定位被拒，請到設定開啟，或改選城市"
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        CLGeocoder().reverseGeocodeLocation(
            location, preferredLocale: Locale(identifier: "zh_TW")) { [weak self] placemarks, _ in
            let name = placemarks?.first?.locality
                ?? placemarks?.first?.administrativeArea
                ?? "目前位置"
            DispatchQueue.main.async {
                guard let self else { return }
                self.place = WeatherSync.Place(
                    id: "current", name: name, latitude: lat, longitude: lon,
                    timezone: TimeZone.current.identifier)
                self.status = "目前位置：\(name)"
                let defaults = UserDefaults.standard
                defaults.set(lat, forKey: "weatherLat")
                defaults.set(lon, forKey: "weatherLon")
                defaults.set(name, forKey: "weatherPlaceName")
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        status = place == nil
            ? "定位失敗，改選城市也可以"
            : "定位失敗，先用上次位置：\(place?.name ?? "目前位置")"
    }
}
