import Foundation
import Security

// Cloud providers added in Settings, for people without a shell config full of launchers. Anything
// that speaks the Anthropic Messages API works. The key lives in the login keychain and nowhere
// else: not in the settings, not in the launch script, not in a log.

struct CloudProvider: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var baseURL: String
    var mainModel: String
    var fastModel: String       // titles, summaries and other background calls

    static let group = "ADDED IN LLM BAR"

    /// Endpoints and ids from the lanes this app has been used with. All editable before saving.
    static let presets: [CloudProvider] = [
        CloudProvider(name: "DeepSeek", baseURL: "https://api.deepseek.com/anthropic", mainModel: "deepseek-v4-pro", fastModel: "deepseek-flash"),
        CloudProvider(name: "Kimi Code", baseURL: "https://api.kimi.com/coding", mainModel: "k3-256k", fastModel: "k3-256k"),
        CloudProvider(name: "OpenRouter", baseURL: "https://openrouter.ai/api", mainModel: "anthropic/claude-sonnet-5.5", fastModel: "anthropic/claude-haiku-5.5"),
        CloudProvider(name: "Vercel AI Gateway", baseURL: "https://ai-gateway.vercel.sh", mainModel: "anthropic/claude-sonnet-5.5", fastModel: "anthropic/claude-haiku-5.5"),
        CloudProvider(name: "Z.ai", baseURL: "https://api.z.ai/api/anthropic", mainModel: "glm-5.3", fastModel: "glm-5.3-flash"),
    ]

    var laneEntry: LaneEntry { LaneEntry(name: name, description: mainModel, group: Self.group, provider: self) }

    /// Trimmed, with the parts Claude Code adds itself removed from the URL.
    var cleaned: CloudProvider {
        func t(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        var p = self
        p.name = t(name); p.mainModel = t(mainModel); p.fastModel = t(fastModel)
        if p.fastModel.isEmpty { p.fastModel = p.mainModel }
        var u = t(baseURL)
        for suffix in ["/", "/messages", "/v1", "/"] where u.hasSuffix(suffix) { u = String(u.dropLast(suffix.count)) }
        p.baseURL = u
        return p
    }

    /// What is wrong with it, nil when it can be saved. Expects a cleaned value.
    func problem(takenNames: [String]) -> String? {
        if name.isEmpty { return "Give it a name." }
        if takenNames.contains(where: { $0.lowercased() == name.lowercased() }) { return "There is already a lane called \(name)." }
        if mainModel.isEmpty { return "Enter the model id." }
        guard let u = URL(string: baseURL), let host = u.host, !host.isEmpty else { return "That isn't a valid URL." }
        let local = ["localhost", "127.0.0.1", "::1"].contains(host)
        if u.scheme != "https", !(u.scheme == "http" && local) { return "Use https, so the key isn't sent in the clear." }
        return nil
    }
}

struct ProviderCheck: Codable, Equatable {
    let status: String      // the same words as the lane probe: ok | auth | balance | ratelimit | down | error | nokey
    let http: Int
    let ms: Int
    let detail: String?
    let at: Date
}

enum ProviderStore {
    static func load() -> [CloudProvider] { decode("providers") ?? [] }
    static func save(_ p: [CloudProvider]) { encode(p, "providers") }
    static func loadChecks() -> [String: ProviderCheck] { decode("providerChecks") ?? [:] }
    static func saveChecks(_ c: [String: ProviderCheck]) { encode(c, "providerChecks") }

    private static func decode<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private static func encode<T: Encodable>(_ v: T, _ key: String) {
        if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: key) }
    }
}

// MARK: - Keychain

enum ProviderKey {
    static let service = "LLM Bar provider"

    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id]
    }

    /// nil on success, otherwise what the keychain said.
    static func save(_ key: String, id: String, label: String) -> String? {
        let data = Data(key.utf8)
        var status = SecItemUpdate(query(id) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(id)
            add[kSecAttrLabel as String] = "LLM Bar: \(label)"
            add[kSecValueData as String] = data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        return status == errSecSuccess ? nil : (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)."
    }

    static func read(_ id: String) -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}

// MARK: - Check

/// Never follows a redirect: that would hand the key to a host the user didn't enter.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
private let checkSession = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

/// One tiny request to the main model, authenticated the way Claude Code does it. Blocks.
func checkProvider(_ p: CloudProvider, key: String?, now: Date = Date()) -> ProviderCheck {
    guard let key, !key.isEmpty else { return ProviderCheck(status: "nokey", http: 0, ms: 0, detail: nil, at: now) }
    guard let url = URL(string: p.baseURL + "/v1/messages") else { return ProviderCheck(status: "error", http: 0, ms: 0, detail: "bad URL", at: now) }
    var r = URLRequest(url: url)
    r.httpMethod = "POST"
    r.timeoutInterval = 30
    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    r.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    r.httpBody = try? JSONSerialization.data(withJSONObject: [
        "model": p.mainModel, "max_tokens": 16, "messages": [["role": "user", "content": "Say OK"]],
    ])
    let started = Date()
    let done = DispatchSemaphore(value: 0)
    var code = 0
    var body = Data()
    checkSession.dataTask(with: r) { data, response, _ in
        code = (response as? HTTPURLResponse)?.statusCode ?? 0
        body = data ?? Data()
        done.signal()
    }.resume()
    done.wait()
    let ms = max(1, Int(Date().timeIntervalSince(started) * 1000))
    let (status, detail) = readCheck(http: code, body: body)
    return ProviderCheck(status: status, http: code, ms: ms, detail: detail?.replacingOccurrences(of: key, with: "[key]"), at: now)
}

/// 200 alone isn't an answer: a proxy or a login page says 200 too. It has to be a message.
func readCheck(http: Int, body: Data) -> (status: String, detail: String?) {
    let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    let error = json?["error"] as? [String: Any]
    let message = ((error?["message"] ?? json?["message"]) as? String).map { String($0.prefix(200)) }
    switch http {
    case 0: return ("down", nil)
    case 200: return json?["content"] is [Any] ? ("ok", nil) : ("error", message ?? "the reply wasn't an Anthropic message")
    case 401, 403: return ("auth", message)
    case 402: return ("balance", message)
    case 429:
        let m = (message ?? "").lowercased()
        return (["balance", "credit", "recharge", "billing"].contains { m.contains($0) } ? "balance" : "ratelimit", message)
    case 300..<400: return ("error", "the URL redirects elsewhere")
    default: return ("error", message)
    }
}

// MARK: - Launch

/// The script a new terminal window runs. It holds no secret: a provider's key is read from the
/// keychain when it starts.
func claudeLaunchScript(baseURL: String, mainModel: String, fastModel: String, keychainID: String?, contextTokens: Int? = nil) -> String {
    let token = keychainID.map {
        """
        token=$(/usr/bin/security find-generic-password -s \(shellQuote(ProviderKey.service)) -a \(shellQuote($0)) -w) || {
          echo "LLM Bar: couldn't read this provider's key from your keychain."
          exit 1
        }
        """
    } ?? "token=local"
    return """
    #!/bin/zsh
    # Written by LLM Bar, replaced on every launch. No key is stored here.
    if ! command -v claude >/dev/null; then
      echo "Claude Code isn't installed. See https://code.claude.com/docs"
      exit 1
    fi
    \(token)
    unset ANTHROPIC_API_KEY CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX
    export ANTHROPIC_AUTH_TOKEN="$token"
    export ANTHROPIC_BASE_URL=\(shellQuote(baseURL))
    export ANTHROPIC_MODEL=\(shellQuote(mainModel))
    export ANTHROPIC_DEFAULT_OPUS_MODEL=\(shellQuote(mainModel))
    export ANTHROPIC_DEFAULT_SONNET_MODEL=\(shellQuote(mainModel))
    export ANTHROPIC_DEFAULT_HAIKU_MODEL=\(shellQuote(fastModel))
    export ANTHROPIC_SMALL_FAST_MODEL=\(shellQuote(fastModel))
    \(contextTokens.map { "export CLAUDE_CODE_MAX_CONTEXT_TOKENS=\($0)\nexport API_TIMEOUT_MS=3000000" } ?? "")
    exec claude "$@"

    """
}

/// Writes the script (readable only by the user) and runs it in a new terminal window.
func openClaudeCode(script: String, name: String) {
    let dir = NSHomeDirectory() + "/Library/Application Support/LLMBar/launch"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = "\(dir)/\(name).zsh"
    guard FileManager.default.createFile(atPath: path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else { return }
    runInTerminal("/bin/zsh \(shellQuote(path))")
}

func openClaudeCode(_ p: CloudProvider) {
    openClaudeCode(script: claudeLaunchScript(baseURL: p.baseURL, mainModel: p.mainModel, fastModel: p.fastModel, keychainID: p.id), name: p.id)
}

/// Claude Code in the places its installers use; the login shell is asked only when it isn't there.
func claudeCodeInstalled() -> Bool {
    let home = NSHomeDirectory()
    let usual = [home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    if usual.contains(where: FileManager.default.isExecutableFile) { return true }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-ilc", "command -v claude"]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}
