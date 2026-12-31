import Foundation

/// Stage 2 QAIC (third-party quick app interconnect).
///
/// Field facts from public sources (no AGPL code copied; field numbers are
/// interoperability facts): Freeband's public command map (which collates
/// Gadgetbridge/AstroBox schema field paths), Gadgetbridge PR #7204/#7250
/// observations of the official app talking to a Band 10, AstroBox host-API
/// docs, and the MiWearBridge README.
///
/// - Envelope: type=field 1, subtype=field 2, response status=field 100.
///   Payload field is type+2, so type 20 (third-party app) → field 22.
/// - 20/0 app list. Reply: 22 → 1 (list) → repeated 1 (one app):
///   {1: package string, 2: sha/fingerprint bytes, 3: version_code,
///    4: can_remove, 5: app_name}.
/// - basic_info = {1: package_name, 2: fingerprint bytes}. The fingerprint
///   is the signing-cert SHA-1 fingerprint as opaque bytes: copy it from
///   the 20/0 reply verbatim, never recompute or hex-encode it.
/// - 20/4 launch (phone→band): 22 → 6 launch_info {1: basic_info, 2: uri}.
/// - 20/6 launched / companion-status query (band→phone):
///   22 → 5 is basic_info itself. Sent when the app starts, including
///   manual launch on the band. Reply with 20/7 or the app thinks the
///   companion is absent.
/// - 20/7 companion status (phone→band): 22 → 8 app_status
///   {1: basic_info, 2: status} with 1=online, 2=offline, 3=uninstalled.
///   This is the signal that opens the band-side interconnect channel.
/// - 20/8 message (phone→band): 22 → 9 message_content
///   {1: basic_info, 2: content bytes (UTF-8 JSON)}.
/// - 20/9 message (band→phone): same message_content structure. Replies
///   such as SF_HANDSHAKE_ACK arrive here, not on 20/8.
/// - A message sent while the app is not open is lost (documented).
enum Qaic {
    static let packageName = "com.mibandapp.bandgpt"

    enum Layout {
        static let commandField = 22
        static let listSubtype: UInt64 = 0
        static let launchSubtype: UInt64 = 4
        static let launchedSubtype: UInt64 = 6
        static let statusSubtype: UInt64 = 7
        static let messageSubtype: UInt64 = 8
        static let incomingMessageSubtype: UInt64 = 9
    }

    struct AppEntry {
        var package: String
        var fingerprint: Data?
        var versionCode: UInt64?
        var name: String?
    }

    private static func basicInfo(package: String = packageName, fingerprint: Data?) -> PBWriter {
        var info = PBWriter()
        info.string(1, package)
        if let fingerprint, !fingerprint.isEmpty {
            info.bytes(2, fingerprint)
        }
        return info
    }

    private static func command(subtype: UInt64, inner: PBWriter) -> Data {
        var command = PBWriter()
        command.varint(1, 20)
        command.varint(2, subtype)
        command.message(Layout.commandField, inner)
        return command.data
    }

    /// 20/0 app list request. Whether the request needs a payload is not
    /// documented; `withEmptyPayload` is the fallback second attempt
    /// (empty 22 → 1).
    static func listCommand(withEmptyPayload: Bool) -> Data {
        guard withEmptyPayload else {
            var command = PBWriter()
            command.varint(1, 20)
            command.varint(2, Layout.listSubtype)
            return command.data
        }
        var inner = PBWriter()
        inner.message(1, PBWriter())
        return command(subtype: Layout.listSubtype, inner: inner)
    }

    /// 20/4 launch BandGPT. The uri looks ignored; send the usual hap uri.
    static func launchCommand(package: String = packageName, fingerprint: Data?) -> Data {
        var launch = PBWriter()
        launch.message(1, basicInfo(package: package, fingerprint: fingerprint))
        launch.string(2, "hap://app/\(package)/pages/index")
        var inner = PBWriter()
        inner.message(6, launch)
        return command(subtype: Layout.launchSubtype, inner: inner)
    }

    /// 20/7 companion status: 1 online, 2 offline.
    static func statusCommand(package: String = packageName, fingerprint: Data?, online: Bool) -> Data {
        var status = PBWriter()
        status.message(1, basicInfo(package: package, fingerprint: fingerprint))
        status.varint(2, online ? 1 : 2)
        var inner = PBWriter()
        inner.message(8, status)
        return command(subtype: Layout.statusSubtype, inner: inner)
    }

    /// 20/8 interconnect message, content as UTF-8 bytes.
    static func messageCommand(package: String = packageName, fingerprint: Data?, json: String) -> Data {
        var content = PBWriter()
        content.message(1, basicInfo(package: package, fingerprint: fingerprint))
        content.bytes(2, Data(json.utf8))
        var inner = PBWriter()
        inner.message(9, content)
        return command(subtype: Layout.messageSubtype, inner: inner)
    }

    // MARK: - Decoding

    private static func field(_ number: Int, in data: Data) -> [PBFields.Field] {
        PBFields(data)?.fields.filter { $0.number == number && $0.wire == 2 } ?? []
    }

    private static func parseBasicInfo(_ data: Data) -> (package: String?, fingerprint: Data?) {
        let package = field(1, in: data).first.flatMap { String(data: $0.bytes, encoding: .utf8) }
        let fingerprint = field(2, in: data).first?.bytes
        return (package, fingerprint)
    }

    /// 20/0 reply → app entries.
    static func parseAppList(_ raw: Data) -> [AppEntry] {
        guard let payload = field(Layout.commandField, in: raw).first?.bytes,
              let list = field(1, in: payload).first?.bytes else { return [] }
        return field(1, in: list).compactMap { entry in
            let info = parseBasicInfo(entry.bytes)
            guard let package = info.package else { return nil }
            let fields = PBFields(entry.bytes)
            return AppEntry(package: package,
                            fingerprint: info.fingerprint,
                            versionCode: fields?.varint(3),
                            name: field(5, in: entry.bytes).first
                                .flatMap { String(data: $0.bytes, encoding: .utf8) })
        }
    }

    /// 20/6 → the basic_info of the app that launched / asks for status.
    static func parseLaunched(_ raw: Data) -> (package: String?, fingerprint: Data?)? {
        guard let payload = field(Layout.commandField, in: raw).first?.bytes,
              let info = field(5, in: payload).first?.bytes else { return nil }
        return parseBasicInfo(info)
    }

    /// 20/9 (or echoed 20/8) → sender basic_info + content string.
    static func parseMessage(_ raw: Data) -> (package: String?, fingerprint: Data?, content: String?)? {
        guard let payload = field(Layout.commandField, in: raw).first?.bytes,
              let content = field(9, in: payload).first?.bytes else { return nil }
        let info = field(1, in: content).first.map { parseBasicInfo($0.bytes) }
        let text = field(2, in: content).first.flatMap { String(data: $0.bytes, encoding: .utf8) }
        return (info?.package, info?.fingerprint, text)
    }

    /// Response status (field 100, 0 = success) when present.
    static func responseStatus(_ raw: Data) -> UInt64? {
        PBFields(raw)?.varint(100)
    }

    static func hexData(_ hex: String) -> Data? {
        let cleaned = hex.filter { !$0.isWhitespace && $0 != ":" && $0 != "-" }
        guard cleaned.count >= 2, cleaned.count % 2 == 0,
              cleaned.allSatisfy(\.isHexDigit) else { return nil }
        var out = Data()
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Diagnostics

    /// Every printable UTF-8 string in the message tree, with field path.
    static func strings(in data: Data, path: String = "", depth: Int = 0) -> [(path: String, text: String)] {
        guard depth < 6, let fields = PBFields(data) else { return [] }
        var found: [(String, String)] = []
        for field in fields.fields where field.wire == 2 {
            let fieldPath = path.isEmpty ? "\(field.number)" : "\(path).\(field.number)"
            if let text = printable(field.bytes) {
                found.append((fieldPath, text))
            }
            found.append(contentsOf: strings(in: field.bytes, path: fieldPath, depth: depth + 1))
        }
        return found
    }

    private static func printable(_ data: Data) -> String? {
        guard data.count >= 2, data.count <= 4096,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let scalars = text.unicodeScalars
        guard scalars.allSatisfy({ !$0.properties.isDefaultIgnorableCodePoint
            && ($0.value >= 0x20 || $0 == "\n" || $0 == "\t") }) else { return nil }
        guard scalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return text
    }

    /// Compact field-tree dump, truncated.
    static func dump(_ data: Data, depth: Int = 0) -> String {
        guard depth < 5, let fields = PBFields(data) else {
            return "<\(data.count)B \(hex(data.prefix(16)))>"
        }
        let parts = fields.fields.map { field -> String in
            switch field.wire {
            case 0:
                return "\(field.number)=\(field.varint)"
            case 2:
                if let text = printable(field.bytes) {
                    let shown = text.count > 80 ? String(text.prefix(80)) + "…" : text
                    return "\(field.number)=\"\(shown)\""
                }
                if depth < 4, PBFields(field.bytes) != nil, field.bytes.count >= 2 {
                    return "\(field.number):{\(dump(field.bytes, depth: depth + 1))}"
                }
                return "\(field.number)=<\(field.bytes.count)B \(hex(field.bytes.prefix(12)))>"
            default:
                return "\(field.number)=<wire\(field.wire) \(field.bytes.count)B>"
            }
        }
        let joined = parts.joined(separator: " ")
        return joined.count > 600 ? String(joined.prefix(600)) + "…" : joined
    }

    /// The SF JSON type inside a payload string, if it is one of ours.
    static func sfType(in text: String) -> String? {
        guard text.contains("SF_") || text.contains("BANDGPT_"),
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        return type
    }
}
