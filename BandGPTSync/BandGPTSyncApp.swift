import SwiftUI
import UniformTypeIdentifiers

@main
struct BandGPTSyncApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @StateObject private var link = BandLink()
    @State private var keys: [BandKey] = []
    @State private var pickingFolder = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Stage 1 驗證") {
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
                    Button("選 Mi Fitness 資料夾讀 AuthKey") { pickingFolder = true }
                    Button("連線＋握手＋讀電量") {
                        link.connect(candidateKeys: keys.map(\.data))
                    }
                    .disabled(keys.isEmpty)
                    Button("斷開", role: .destructive) { link.disconnect() }
                } footer: {
                    Text("先關 Mi Fitness 背景重新整理，不要解除配對、不要重置手環。AuthKey 只存這支手機的 Keychain，不上傳。")
                }
                if let message {
                    Section("訊息") { Text(message).font(.footnote) }
                }
                Section("診斷 log") {
                    ForEach(Array(link.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.footnote.monospaced())
                    }
                }
            }
            .navigationTitle("BandGPT Sync")
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url):
                    do {
                        keys = try KeyLoader.load(from: url)
                        Vault.setBandKeys(keys.map(\.hex), for: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
                        message = "讀到 \(keys.count) 把鑰匙，已存 Keychain。"
                    } catch {
                        message = error.localizedDescription
                    }
                case .failure(let error):
                    message = error.localizedDescription
                }
            }
            .onAppear {
                let stored = Vault.bandKeys(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
                if keys.isEmpty, !stored.isEmpty {
                    keys = stored.map { BandKey(hex: $0) }
                }
            }
        }
    }
}
