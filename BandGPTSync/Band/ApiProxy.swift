import Foundation

/// Stage 3: the phone-side API settings plus the SimpleFetch-compatible
/// HTTPS proxy. The band sends SF_REQUEST (id / url / method / headers /
/// body / timeout); this app executes it over HTTPS and answers with
/// SF_RESPONSE message(s) the band's onResponse already understands
/// (plain body when small, base64 chunks when large).
///
/// Settings are user-filled in the app and stored only in this phone's
/// Keychain (device-only, via Vault). Nothing is hardcoded, and the API
/// key is never logged: logs carry host / method / status / byte counts
/// and at most the key's last four characters.
struct ApiConfig: Equatable {
    var baseUrl: String
    var model: String
    var apiKey: String

    var isComplete: Bool {
        baseUrl.lowercased().hasPrefix("https://") && !model.isEmpty && apiKey.count >= 8
    }

    /// Display form: never the key itself, only its last four characters.
    var maskedKey: String {
        apiKey.isEmpty ? "未填" : "••••••••" + String(apiKey.suffix(4))
    }

    /// baseUrl may be ".../v1" or the full ".../chat/completions".
    var chatCompletionsUrl: String {
        var url = baseUrl
        while url.hasSuffix("/") { url.removeLast() }
        if url.hasSuffix("/chat/completions") { return url }
        return url + "/chat/completions"
    }
}

enum ApiConfigStore {
    private static let baseUrlAccount = "api-base-url"
    private static let modelAccount = "api-model"
    private static let keyAccount = "api-key"

    static func load() -> ApiConfig {
        ApiConfig(baseUrl: Vault.get(baseUrlAccount) ?? "",
                  model: Vault.get(modelAccount) ?? "",
                  apiKey: Vault.get(keyAccount) ?? "")
    }

    /// An empty new key keeps the saved one: a blank field must never
    /// wipe the key already stored (same rule as the old synchronizer).
    @discardableResult
    static func save(baseUrl: String, model: String, newKey: String) -> ApiConfig {
        let old = load()
        var cleanBase = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanBase.hasSuffix("/") { cleanBase.removeLast() }
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = ApiConfig(baseUrl: cleanBase,
                               model: cleanModel,
                               apiKey: trimmedKey.isEmpty ? old.apiKey : trimmedKey)
        Vault.set(config.baseUrl, for: baseUrlAccount)
        Vault.set(config.model, for: modelAccount)
        Vault.set(config.apiKey, for: keyAccount)
        return config
    }
}

enum SfProxy {
    struct Outcome {
        var messages: [String]
        var logs: [String]
        var summary: String
        var ok: Bool
    }

    private struct Request {
        var id: String
        var url: String
        var method: String
        var headers: [String: String]
        var body: String?
        var timeoutMs: Int
    }

    private struct ProxyFailure: Error {
        var message: String
    }

    // MARK: - Parsing / summaries (log-safe: no headers, no body, no query)

    private static func parse(_ text: String) -> Request? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "SF_REQUEST",
              let payload = object["data"] as? [String: Any] else { return nil }
        var headers: [String: String] = [:]
        if let raw = payload["headers"] as? [String: Any] {
            for (name, value) in raw {
                if let value = value as? String { headers[name] = value }
            }
        }
        let method = (payload["method"] as? String ?? "GET").uppercased()
        return Request(id: payload["id"] as? String ?? "",
                       url: payload["url"] as? String ?? "",
                       method: method,
                       headers: headers,
                       body: payload["body"] as? String,
                       timeoutMs: (payload["timeout"] as? NSNumber)?.intValue ?? 15_000)
    }

    /// One-line, log-safe description of an SF_REQUEST payload.
    static func summary(of text: String) -> String {
        guard let request = parse(text) else { return "SF_REQUEST（解析失敗）" }
        let host = URL(string: request.url)?.host ?? "?"
        return "SF_REQUEST id=\(request.id) \(request.method) \(host)"
    }

    static func requestId(of text: String) -> String? {
        parse(text)?.id
    }

    // MARK: - Execution

    /// Execute one SF_REQUEST. When the user-filled API settings are
    /// complete and the request is a chat-completions call, the phone's
    /// baseUrl / model / key win over whatever the band sent, so the
    /// settings in this app are the single source of truth. Otherwise the
    /// request is proxied as sent (the band may already hold a config
    /// pushed earlier). HTTPS only; GET/POST only.
    static func execute(text: String, config: ApiConfig) async -> Outcome {
        guard let request = parse(text) else {
            return Outcome(messages: [errorMessage(id: "", error: "SF_REQUEST 解析失敗")],
                           logs: ["✗ SF_REQUEST 解析失敗（不是預期的 JSON 格式）"],
                           summary: "解析失敗", ok: false)
        }
        var logs: [String] = []
        do {
            let (urlRequest, usedConfig, secrets) = try build(request, config: config)
            let host = urlRequest.url?.host ?? "?"
            logs.append("→ 代打 \(request.method) \(host)\(usedConfig ? "（用 App 裡填的 API 設定，key \(config.maskedKey)，model \(config.model)）" : "（用手環送來的設定）")")
            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard data.count <= 1_000_000 else {
                throw ProxyFailure(message: "API 回覆太大（\(data.count) bytes），手環收不了")
            }
            let messages = responseMessages(id: request.id, statusCode: statusCode,
                                            body: data, secrets: secrets)
            logs.append("← 代打完成 HTTP \(statusCode)，\(data.count) bytes，回 SF_RESPONSE \(messages.count) 則")
            return Outcome(messages: messages, logs: logs,
                           summary: "HTTP \(statusCode)", ok: statusCode == 200)
        } catch let failure as ProxyFailure {
            logs.append("✗ 代打失敗：\(failure.message)")
            return Outcome(messages: [errorMessage(id: request.id, error: failure.message)],
                           logs: logs, summary: failure.message, ok: false)
        } catch let error as URLError {
            let message: String
            switch error.code {
            case .timedOut: message = "代打逾時（API 沒在時間內回覆）"
            case .notConnectedToInternet, .networkConnectionLost: message = "手機沒網路，代打不了"
            case .cannotFindHost, .dnsLookupFailed: message = "找不到 API 主機（baseUrl 打錯？）"
            case .secureConnectionFailed, .serverCertificateUntrusted: message = "HTTPS 連線失敗（憑證問題）"
            default: message = "代打失敗：\(error.localizedDescription)"
            }
            logs.append("✗ \(message)（URLError \(error.code.rawValue)）")
            return Outcome(messages: [errorMessage(id: request.id, error: message)],
                           logs: logs, summary: message, ok: false)
        } catch {
            let message = "代打失敗：\(error.localizedDescription)"
            logs.append("✗ \(message)")
            return Outcome(messages: [errorMessage(id: request.id, error: message)],
                           logs: logs, summary: message, ok: false)
        }
    }

    private static func build(_ request: Request, config: ApiConfig) throws -> (URLRequest, Bool, [String]) {
        guard request.method == "GET" || request.method == "POST" else {
            throw ProxyFailure(message: "不支援的 method：\(request.method)")
        }
        var urlString = request.url
        var headers = request.headers
        var body = request.body
        var usedConfig = false

        let isChatCall = urlString.contains("/chat/completions")
            || headers.keys.contains { $0.lowercased() == "authorization" }
            || (body?.contains("\"messages\"") ?? false)
        if config.isComplete && isChatCall {
            urlString = config.chatCompletionsUrl
            headers = headers.filter { $0.key.lowercased() != "authorization" }
            headers["Authorization"] = "Bearer " + config.apiKey
            if let originalBody = body {
                body = replacingModel(in: originalBody, with: config.model)
            }
            usedConfig = true
        } else if !config.isComplete && isChatCall
                    && !headers.keys.contains(where: { $0.lowercased() == "authorization" }) {
            throw ProxyFailure(message: "還沒填 API 設定：先在手機 App 填 baseUrl / model / key 並儲存")
        }

        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https", url.host != nil else {
            throw ProxyFailure(message: "只允許 https:// 網址（baseUrl 要以 https:// 開頭）")
        }

        var secrets: [String] = []
        if !config.apiKey.isEmpty { secrets.append(config.apiKey) }
        for (name, value) in Array(request.headers) + Array(headers) where name.lowercased() == "authorization" {
            let token = value.replacingOccurrences(of: "Bearer ", with: "")
                .trimmingCharacters(in: .whitespaces)
            if token.count >= 8 { secrets.append(token) }
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        let timeoutSeconds = Double(min(max(request.timeoutMs, 1_000), 45_000)) / 1_000
        urlRequest.timeoutInterval = timeoutSeconds
        let hopByHop: Set<String> = ["host", "content-length", "connection",
                                     "accept-encoding", "transfer-encoding"]
        for (name, value) in headers where !hopByHop.contains(name.lowercased()) {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if urlRequest.value(forHTTPHeaderField: "User-Agent") == nil {
            urlRequest.setValue("BandGPTSync/0.3.0", forHTTPHeaderField: "User-Agent")
        }
        if request.method == "POST", let body {
            urlRequest.httpBody = Data(body.utf8)
            if urlRequest.value(forHTTPHeaderField: "Content-Type") == nil {
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        return (urlRequest, usedConfig, secrets)
    }

    private static func replacingModel(in body: String, with model: String) -> String {
        guard let data = body.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["messages"] != nil else { return body }
        object["model"] = model
        guard let encoded = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: encoded, encoding: .utf8) else { return body }
        return text
    }

    // MARK: - SF_RESPONSE building

    /// Small UTF-8 body: one plain message. Larger: base64 chunks the
    /// band reassembles (chunk/totalChunks, 1-based). Chunk size stays
    /// modest because the interconnect message limit is undocumented.
    private static func responseMessages(id: String, statusCode: Int,
                                         body: Data, secrets: [String]) -> [String] {
        var cleanBody = body
        if let text = String(data: body, encoding: .utf8) {
            cleanBody = Data(scrub(text, secrets: secrets).utf8)
            if cleanBody.count <= 6_000 {
                return [jsonMessage([
                    "type": "SF_RESPONSE", "status": "OK",
                    "data": ["id": id, "statusCode": statusCode,
                             "body": String(data: cleanBody, encoding: .utf8) ?? "",
                             "chunk": 0, "totalChunks": 0],
                ])]
            }
        }
        let encoded = cleanBody.base64EncodedString()
        let chunkSize = 6_000
        let total = max(1, (encoded.count + chunkSize - 1) / chunkSize)
        return (0..<total).map { index in
            let start = encoded.index(encoded.startIndex, offsetBy: index * chunkSize)
            let end = encoded.index(start, offsetBy: min(chunkSize, encoded.distance(from: start, to: encoded.endIndex)))
            var payload: [String: Any] = ["id": id, "body": String(encoded[start..<end]),
                                          "chunk": index + 1, "totalChunks": total]
            if index == 0 { payload["statusCode"] = statusCode }
            return jsonMessage(["type": "SF_RESPONSE", "status": "OK", "data": payload])
        }
    }

    private static func errorMessage(id: String, error: String) -> String {
        jsonMessage([
            "type": "SF_RESPONSE", "status": error,
            "data": ["id": id, "statusCode": 0, "body": error, "error": error],
        ])
    }

    private static func jsonMessage(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// The key must never reach the band display or any log, even if an
    /// API echoes it back in an error body.
    private static func scrub(_ text: String, secrets: [String]) -> String {
        var result = text
        for secret in secrets where secret.count >= 8 {
            result = result.replacingOccurrences(of: secret, with: "****")
        }
        return result
    }
}
