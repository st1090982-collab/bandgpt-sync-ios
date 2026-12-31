// Adapted from Freeband (https://github.com/cobanov/freeband), MIT License,
// Copyright (c) 2026 Mert Cobanov. See LICENSE-Freeband.txt.
import Foundation
import Security
import SQLite3

/// One device entry from Mi Fitness's VirtualDevice_registerList.
struct BandKey: Equatable {
    let name: String
    let mac: String?
    let hex: String

    /// Never shows the key itself, only its last four characters.
    var masked: String { String(repeating: "•", count: 8) + hex.suffix(4) }

    var data: Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return out
    }
}

enum KeyLoader {
    enum Failure: LocalizedError {
        case noManifest, unreadable(String), noKeys(String)

        var errorDescription: String? {
            switch self {
            case .noManifest: return "選的資料夾裡找不到 VirtualDevice_registerList/manifest.sqlite。請選「小米運動健康」資料夾本身（進去後按右上角「打開」），或改用手動貼上 AuthKey。"
            case .unreadable(let why): return "讀不了 manifest.sqlite：\(why)"
            case .noKeys(let diagnostics): return "manifest 裡找不到 encryptKey。細節：\(diagnostics)"
            }
        }
    }

    /// Accepts the Mi Fitness folder (or any folder above the manifest, or the manifest itself)
    /// and returns every device key found in the registerList_* entries.
    ///
    /// Bounded breadth-first search (depth ≤ 6) instead of a full recursive
    /// enumeration: the Mi Fitness folder contains large caches, and walking
    /// all of it synchronously on the main thread froze the UI and looked
    /// like "tapping Open does nothing". Every step is reported via `log`
    /// (never key material) so failures are visible in the app.
    static func load(from url: URL, log: @escaping (String) -> Void = { _ in }) throws -> [BandKey] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        log("security-scoped 存取：\(scoped ? "成功" : "不需要或失敗")")

        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        log("路徑存在：\(exists)，是資料夾：\(isDirectory.boolValue)")
        guard exists else { throw Failure.unreadable("選的路徑不存在或沒有存取權") }

        var manifests: [URL] = []
        if !isDirectory.boolValue {
            if url.lastPathComponent == "manifest.sqlite" { manifests = [url] }
        } else {
            var queue: [(URL, Int)] = [(url, 0)]
            var visited = 0
            var errorsLogged = 0
            while !queue.isEmpty {
                let (dir, depth) = queue.removeFirst()
                visited += 1
                if dir.lastPathComponent == "VirtualDevice_registerList" {
                    let manifest = dir.appendingPathComponent("manifest.sqlite")
                    if FileManager.default.fileExists(atPath: manifest.path) {
                        manifests.append(manifest)
                        log("找到 manifest（深度 \(depth)）：…/\(dir.deletingLastPathComponent().lastPathComponent)/VirtualDevice_registerList/manifest.sqlite")
                    }
                }
                guard depth < 6 else { continue }
                do {
                    let children = try FileManager.default.contentsOfDirectory(
                        at: dir,
                        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                        options: [.skipsHiddenFiles])
                    for child in children {
                        let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        if values?.isDirectory == true, values?.isSymbolicLink != true {
                            queue.append((child, depth + 1))
                        }
                    }
                } catch {
                    if errorsLogged < 3 {
                        errorsLogged += 1
                        log("讀不了子資料夾 \(dir.lastPathComponent)：\(error.localizedDescription)")
                    }
                }
                if visited % 200 == 0 { log("搜尋中…已看 \(visited) 個資料夾") }
            }
            log("搜尋完成：看過 \(visited) 個資料夾，找到 \(manifests.count) 個 manifest")
        }
        guard !manifests.isEmpty else { throw Failure.noManifest }

        var keys: [BandKey] = []
        var diagnostics: [String] = []
        for manifest in manifests.sorted(by: { $0.path < $1.path }) {
            let (found, notes) = try readManifest(manifest)
            diagnostics.append(notes)
            log("manifest 解析：\(notes)")
            for key in found where !keys.contains(key) {
                keys.append(key)
            }
        }
        guard !keys.isEmpty else {
            throw Failure.noKeys("\(manifests.count) manifest; " + diagnostics.joined(separator: " | "))
        }
        log("共讀到 \(keys.count) 把鑰匙")
        return keys
    }

    /// The manifest is a YYKVStorage cache: a value sits in `inline_data`, or, when it is large,
    /// in `data/<filename>` next to manifest.sqlite. The entry name carries the Xiaomi server
    /// region (registerList_de, registerList_sg, ...). The database is copied with its WAL files
    /// to a temporary folder before it is opened. Diagnostics never contain key material.
    private static func readManifest(_ manifest: URL) throws -> ([BandKey], String) {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        for suffix in ["", "-wal", "-shm"] {
            let source = URL(fileURLWithPath: manifest.path + suffix)
            if fm.fileExists(atPath: source.path) {
                try fm.copyItem(at: source, to: work.appendingPathComponent("manifest.sqlite" + suffix))
            }
        }

        var db: OpaquePointer?
        guard sqlite3_open(work.appendingPathComponent("manifest.sqlite").path, &db) == SQLITE_OK else {
            throw Failure.unreadable(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_close(db) }

        func rows(_ sql: String) throws -> [[Any?]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw Failure.unreadable(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            var out: [[Any?]] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                out.append((0..<sqlite3_column_count(statement)).map { i -> Any? in
                    switch sqlite3_column_type(statement, i) {
                    case SQLITE_TEXT: return String(cString: sqlite3_column_text(statement, i))
                    case SQLITE_BLOB:
                        guard let bytes = sqlite3_column_blob(statement, i) else { return Data() }
                        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, i)))
                    case SQLITE_INTEGER: return Int(sqlite3_column_int64(statement, i))
                    default: return nil
                    }
                })
            }
            return out
        }

        let entries = try rows("select key, inline_data, filename from manifest where key like 'registerList%'")
        guard !entries.isEmpty else {
            let names = try rows("select key from manifest limit 15").compactMap { $0[0] as? String }
            return ([], "no registerList entry; entries: \(names)")
        }

        var keys: [BandKey] = []
        var notes: [String] = []
        for entry in entries {
            let name = entry[0] as? String ?? "?"
            var blob = entry[1] as? Data ?? Data()
            var source = "inline \(blob.count)B"
            if blob.isEmpty, let file = entry[2] as? String, !file.isEmpty {
                let path = manifest.deletingLastPathComponent().appendingPathComponent("data").appendingPathComponent(file)
                blob = (try? Data(contentsOf: path)) ?? Data()
                source = "data/ file \(blob.count)B"
            }
            let found = parseRegisterList(blob)
            keys += found
            notes.append("\(name): \(source), bplist=\(blob.starts(with: Data("bplist".utf8))), key=\(found.count)")
        }
        return (keys, notes.joined(separator: "; "))
    }

    /// Finds device dictionaries with an encryptKey in a keyed archive (custom class objects or
    /// NSDictionary), a plain plist, or JSON.
    static func parseRegisterList(_ blob: Data) -> [BandKey] {
        let root = (try? PropertyListSerialization.propertyList(from: blob, format: nil))
            ?? (try? JSONSerialization.jsonObject(with: blob))
        guard let root else { return [] }

        let objects = (root as? [String: Any])?["$objects"] as? [Any]
        func deref(_ value: Any?) -> Any? {
            guard let value else { return nil }
            if let objects, let index = uidIndex(value) {
                guard index < objects.count, (objects[index] as? String) != "$null" else { return nil }
                return objects[index]
            }
            return value
        }
        func text(_ value: Any?) -> String? {
            switch deref(value) {
            case let s as String: return s
            case let d as Data: return d.map { String(format: "%02x", $0) }.joined()
            case let wrapped as [String: Any]:
                return text(wrapped["NS.string"]) ?? text(wrapped["NS.bytes"]) ?? text(wrapped["NS.data"])
            default: return nil
            }
        }

        var dictionaries: [[String: Any]] = []
        if let objects {
            for case let object as [String: Any] in objects {
                if let names = object["NS.keys"] as? [Any], let values = object["NS.objects"] as? [Any] {
                    var dict: [String: Any] = [:]
                    for (name, value) in zip(names, values) {
                        if let name = text(name) { dict[name] = value }
                    }
                    dictionaries.append(dict)
                } else {
                    dictionaries.append(object)
                }
            }
        } else {
            func walk(_ node: Any) {
                if let dict = node as? [String: Any] {
                    dictionaries.append(dict)
                    dict.values.forEach(walk)
                } else if let list = node as? [Any] {
                    list.forEach(walk)
                }
            }
            walk(root)
        }

        var keys: [BandKey] = []
        for dict in dictionaries {
            guard let field = dict.keys.first(where: { $0.lowercased().replacingOccurrences(of: "_", with: "") == "encryptkey" }),
                  var hex = text(dict[field])?.lowercased() else { continue }
            if hex.hasPrefix("0x") { hex.removeFirst(2) }
            guard hex.count == 32, hex.allSatisfy(\.isHexDigit) else { continue }
            let key = BandKey(name: text(dict["name"]) ?? text(dict["deviceName"]) ?? "(isimsiz)",
                              mac: text(dict["mac"]) ?? text(dict["randomMac"]) ?? text(dict["bleMac"]),
                              hex: hex)
            if !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    /// NSKeyedArchiver references are CFKeyedArchiverUID values, which Swift only exposes
    /// through their description: "<CFKeyedArchiverUID 0x…>{value = 12}".
    private static func uidIndex(_ value: Any) -> Int? {
        let text = String(describing: value)
        guard text.contains("CFKeyedArchiverUID"),
              let range = text.range(of: #"value = (\d+)"#, options: .regularExpression) else { return nil }
        return Int(text[range].dropFirst("value = ".count))
    }
}

/// Secrets live only in this app's Keychain on the phone: one auth key per band and the hub
/// token. Items are device-only and never sync to iCloud.
enum Vault {
    private static let service = "com.mibandapp.bandgptsync"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func set(_ value: String, for account: String) {
        SecItemDelete(query(account) as CFDictionary)
        var item = query(account)
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    static func get(_ account: String) -> String? {
        var item = query(account)
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func remove(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }

    /// Candidate keys for a band, the one that last authenticated first. Mi Fitness can keep an
    /// old binding's key next to the new one after a band is reset and paired again.
    static func bandKeys(_ bandID: UUID) -> [String] {
        let account = "band-key-\(bandID.uuidString)"
        guard let stored = get(account) else { return [] }
        return stored.split(separator: ",").map(String.init).filter { $0.count == 32 }
    }

    static func setBandKeys(_ keys: [String], for bandID: UUID) {
        var unique: [String] = []
        for key in keys.map({ $0.lowercased() }) where !unique.contains(key) { unique.append(key) }
        if unique.isEmpty { removeBandKey(bandID) } else { set(unique.joined(separator: ","), for: "band-key-\(bandID.uuidString)") }
    }

    static func bandKey(_ bandID: UUID) -> String? { bandKeys(bandID).first }
    static func removeBandKey(_ bandID: UUID) { remove("band-key-\(bandID.uuidString)") }

}

extension BandKey {
    /// Mi Fitness can list one band several times (old and new bindings, several caches):
    /// one group per MAC, or per name when there is no MAC.
    static func groupedByBand(_ keys: [BandKey]) -> [[BandKey]] {
        var order: [String] = []
        var groups: [String: [BandKey]] = [:]
        for key in keys {
            let id = key.macSuffix ?? key.name.trimmingCharacters(in: .whitespaces).lowercased()
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(key)
        }
        return order.compactMap { groups[$0] }
    }

    /// A "Pro" name wins (a Band 10 is never called Pro), then the longest.
    static func bestName(_ group: [BandKey]) -> String {
        let names = group.map { $0.name.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return names.first { $0.localizedCaseInsensitiveContains("pro") } ?? names.max { $0.count < $1.count } ?? "Xiaomi Smart Band 10"
    }

    init(hex: String) {
        self.init(name: "", mac: nil, hex: hex)
    }

    /// Last four hex digits of the MAC, as in the band's advertised name.
    var macSuffix: String? {
        guard let mac else { return nil }
        let hex = mac.uppercased().filter(\.isHexDigit)
        return hex.count >= 4 ? String(hex.suffix(4)) : nil
    }
}
