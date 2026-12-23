import Foundation

// Every path below can be overridden via env var so this isn't tied to one
// machine's folder layout — LLM Bar is a public app, not everyone has
// this exact llama-cpp-setup convention.
func env(_ key: String, default def: String) -> String {
    ProcessInfo.processInfo.environment[key] ?? def
}

// Resolved per access (env var > Settings window > default) so the Settings window takes effect live.
var LCP_MODELS_DIR: String { AppSettings.shared.string(AppSettings.lcpDir) }
var LCP_PIDFILE: String { AppSettings.shared.string(AppSettings.lcpPidfile) }
var HF_CACHE_DIR: String { AppSettings.shared.string(AppSettings.hfCache) }
var OLLAMA_HOST: String { AppSettings.shared.string(AppSettings.ollamaHost) }
var OLLAMA_TAGS_URL: URL { URL(string: OLLAMA_HOST + "/api/tags") ?? URL(string: "http://127.0.0.1:11434/api/tags")! }

let byteFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.allowedUnits = [.useGB, .useMB]
    f.countStyle = .file
    return f
}()

struct ModelEntry: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let sizeBytes: Int64
    let path: String?      // for "reveal in Finder" / server start target
    let isCloud: Bool
}

func fileSize(_ path: String) -> Int64 {
    (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
}

func directorySize(_ path: String) -> Int64 {
    guard let enumerator = FileManager.default.enumerator(atPath: path) else { return 0 }
    var total: Int64 = 0
    for case let file as String in enumerator {
        total += fileSize(path + "/" + file)
    }
    return total
}

func isProcessAlive(_ pid: Int32) -> Bool {
    kill(pid, 0) == 0
}

// MARK: - lcp (llama.cpp local models)

func lcpServerPid() -> Int32? {
    guard let pidStr = try? String(contentsOfFile: LCP_PIDFILE, encoding: .utf8),
          let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
          isProcessAlive(pid),
          isLlamaServer(processArguments(pid), serverPath: LCP_SERVER_PATH) else {
        return nil
    }
    return pid
}

func lcpServerRunning() -> Bool {
    lcpServerPid() != nil
}

let shardRegex = try! NSRegularExpression(pattern: #"^(.+)-(\d{5})-of-(\d{5})\.gguf$"#)

/// GGUF files grouped into startable models. Vision projectors (mmproj) are companions of a
/// model, not models: llama-server can't run one alone.
func groupGgufs(_ files: [String]) -> (singles: [String], shards: [String: [String]]) {
    var shards: [String: [String]] = [:]
    var singles: [String] = []
    for f in files.sorted() where f.hasSuffix(".gguf") && !f.lowercased().contains("mmproj") {
        let range = NSRange(f.startIndex..<f.endIndex, in: f)
        if let m = shardRegex.firstMatch(in: f, range: range),
           let prefixRange = Range(m.range(at: 1), in: f),
           let totalRange = Range(m.range(at: 3), in: f) {
            shards["\(f[prefixRange])|\(f[totalRange])", default: []].append(f)
        } else {
            singles.append(f)
        }
    }
    return (singles, shards)
}

func fetchLcpModels() -> [ModelEntry] {
    let dir = LCP_MODELS_DIR   // once: resolving it can read the shell config
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
    // Follow symlinks: a linked model costs its real size in memory, not the link's few bytes.
    func size(_ f: String) -> Int64 { fileSize(((dir + "/" + f) as NSString).resolvingSymlinksInPath) }

    let (singles, shards) = groupGgufs(files)
    var entries = singles.map { ModelEntry(name: $0, sizeBytes: size($0), path: dir + "/" + $0, isCloud: false) }
    for (key, parts) in shards {
        entries.append(ModelEntry(
            name: "\(key.split(separator: "|")[0]).gguf (\(parts.count) shards)",
            sizeBytes: parts.reduce(Int64(0)) { $0 + size($1) },
            path: dir + "/" + parts[0],   // parts are sorted, so this is shard 1
            isCloud: false
        ))
    }
    return entries.sorted { $0.name < $1.name }
}

// MARK: - Ollama

/// nil when Ollama didn't answer, which is not the same as having no models.
func fetchOllamaModels() -> [ModelEntry]? {
    var request = URLRequest(url: OLLAMA_TAGS_URL)
    request.timeoutInterval = 1.5

    let semaphore = DispatchSemaphore(value: 0)
    var result: [ModelEntry] = []
    var reached = false

    let task = URLSession.shared.dataTask(with: request) { data, _, _ in
        defer { semaphore.signal() }
        guard let data = data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else {
            return
        }
        reached = true
        for m in models {
            guard let name = m["name"] as? String else { continue }
            let isCloud = m["remote_host"] != nil
            let size = (m["size"] as? NSNumber)?.int64Value ?? 0
            result.append(ModelEntry(name: name, sizeBytes: isCloud ? 0 : size, path: nil, isCloud: isCloud))
        }
    }
    task.resume()
    _ = semaphore.wait(timeout: .now() + 2.0)

    if !reached { return nil }
    return result.sorted { $0.name < $1.name }
}

// MARK: - Hugging Face cache

func fetchHfCacheModels() -> [ModelEntry] {
    guard let dirs = try? FileManager.default.contentsOfDirectory(atPath: HF_CACHE_DIR) else {
        return []
    }
    let repoDirs = dirs.filter { $0.hasPrefix("models--") }
    return repoDirs.map { d in
        let path = HF_CACHE_DIR + "/" + d
        let name = d.replacingOccurrences(of: "models--", with: "").replacingOccurrences(of: "--", with: "/")
        return ModelEntry(name: name, sizeBytes: DirectorySizeCache.shared.size(path), path: path, isCloud: false)
    }.sorted { $0.name < $1.name }
}
