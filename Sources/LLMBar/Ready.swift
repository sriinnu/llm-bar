import Foundation

// "What can I code with right now?" One list over local and cloud models, built only from things
// that were checked: free memory, what is loaded, what Ollama says a model can do, and what the
// last lane probe really proved. Pure logic here; ReadyTab.swift draws it.

// MARK: - Local: does it fit

enum Fit: Equatable {
    case loaded
    case loading
    case fits
    case tight                  // fits, but leaves under 2 GB
    case short(Int64)           // bytes missing
}

/// `reclaimable` is what opening this model frees first (the llama-server it replaces).
func modelFit(bytes: Int64, available: Int64, reclaimable: Int64 = 0) -> Fit {
    guard available > 0 else { return .tight }   // the kernel didn't say, so don't promise
    let left = available + reclaimable - memoryNeeded(bytes)
    if left < 0 { return .short(-left) }
    return left < 2_000_000_000 ? .tight : .fits
}

struct LocalPick: Identifiable, Equatable {
    var id: String { speedKey(source, model) }
    let model: ModelEntry
    let source: ModelSource
    let fit: Fit
    let speed: SpeedResult?
}

// MARK: - Cloud: what the probe proved

enum LaneProof: Equatable {
    case answered(ms: Int)      // this lane's own endpoint and model replied
    case keyWorks(String?)      // only its key was tested, through another lane or a model listing
    case failed(String)
    case unchecked
}

/// A probe older than this says nothing about now. The daily run plus half a day of slack.
let LANE_PROOF_MAX_AGE: TimeInterval = 36 * 3600

func laneProof(_ s: LaneStatus?, probedAt: Date?, now: Date = Date()) -> LaneProof {
    guard let s, let probedAt, now.timeIntervalSince(probedAt) < LANE_PROOF_MAX_AGE else { return .unchecked }
    switch s.status {
    case "ok":
        if let other = s.shared_with { return .keyWorks(other) }
        return s.ms > 0 ? .answered(ms: s.ms) : .keyWorks(nil)
    case "auth": return .failed("key rejected")
    case "balance": return .failed("out of credit")
    case "ratelimit": return .failed("rate limited")
    case "nokey": return .failed("no key")
    case "down": return .failed("not reachable")
    default: return .failed(s.http > 0 ? "error \(s.http)" : "error")
    }
}

struct CloudPick: Identifiable, Equatable {
    var id: String { lane.name }
    let lane: LaneEntry
    let proof: LaneProof
    let testedModel: String?    // the model that replied; a lane can open others too
}

struct NotNow: Identifiable, Equatable {
    let id: String
    let name: String
    let reason: String
}

// MARK: - The list

struct ReadyList: Equatable {
    var local: [LocalPick] = []
    var cloud: [CloudPick] = []
    var notNow: [NotNow] = []
}

struct OllamaLoaded: Equatable {
    let name: String
    let bytes: Int64
}

struct ReadyInput {
    var lcpModels: [ModelEntry] = []
    var lcpState: ServerState = .stopped
    var lcpActivePath: String?
    var ollamaModels: [ModelEntry] = []
    var ollamaLoaded: [OllamaLoaded] = []
    var ollamaCapabilities: [String: [String]] = [:]
    var available: Int64 = 0
    var speeds: [String: SpeedResult] = [:]
    var lanes: [LaneEntry] = []
    var laneStatus: [String: LaneStatus] = [:]
    var probedAt: Date?
    var checkedAt: [String: Date] = [:]     // per lane, for providers checked on their own
    var now = Date()
}

/// Claude Code works through tool calls, so a model without them (every embedding model) is left
/// out. When Ollama doesn't report capabilities, the model stays in.
func canDriveClaudeCode(_ capabilities: [String]?) -> Bool {
    guard let c = capabilities, !c.isEmpty else { return true }
    return c.contains("completion") && c.contains("tools")
}

func buildReady(_ i: ReadyInput) -> ReadyList {
    var out = ReadyList()
    let active = i.lcpModels.first { $0.path != nil && $0.path == i.lcpActivePath }
    let reclaimable = i.lcpState == .running ? active.map { $0.sizeBytes } ?? 0 : 0

    func add(_ m: ModelEntry, _ source: ModelSource, _ fit: Fit) {
        out.local.append(LocalPick(model: m, source: source, fit: fit, speed: i.speeds[speedKey(source, m)]))
    }
    for m in i.lcpModels {
        if m == active, i.lcpState == .running { add(m, .lcp, .loaded) }
        else if m == active, i.lcpState == .starting { add(m, .lcp, .loading) }
        else { add(m, .lcp, modelFit(bytes: m.sizeBytes, available: i.available, reclaimable: reclaimable)) }
    }
    for m in i.ollamaModels where canDriveClaudeCode(i.ollamaCapabilities[m.name]) {
        if m.isCloud { out.notNow.append(NotNow(id: speedKey(.ollama, m), name: m.name, reason: "Ollama cloud, not checked")) }
        else if i.ollamaLoaded.contains(where: { $0.name == m.name }) { add(m, .ollama, .loaded) }
        else { add(m, .ollama, modelFit(bytes: m.sizeBytes, available: i.available)) }
    }

    for lane in i.lanes {
        let s = i.laneStatus[lane.name]
        let proof = laneProof(s, probedAt: lane.provider == nil ? i.probedAt : i.checkedAt[lane.name], now: i.now)
        switch proof {
        case .answered: out.cloud.append(CloudPick(lane: lane, proof: proof, testedModel: s?.model))
        case .keyWorks: out.cloud.append(CloudPick(lane: lane, proof: proof, testedModel: nil))
        case .failed(let why): out.notNow.append(NotNow(id: "lane|" + lane.name, name: lane.name, reason: why))
        case .unchecked: out.notNow.append(NotNow(id: "lane|" + lane.name, name: lane.name, reason: "not checked recently"))
        }
    }

    func localRank(_ p: LocalPick) -> Int {
        switch p.fit { case .loaded: 0; case .loading: 1; case .fits: 2; case .tight: 3; case .short: 4 }
    }
    // Loaded first, then by measured speed; models that don't fit come last, the closest one first.
    func localOrder(_ p: LocalPick) -> (Int, Double, String) {
        if case .short(let bytes) = p.fit { return (4, Double(bytes), p.model.name) }
        return (localRank(p), -(p.speed?.tokensPerSecond ?? 0), p.model.name)
    }
    out.local.sort { localOrder($0) < localOrder($1) }
    func cloudRank(_ p: CloudPick) -> Int { if case .answered(let ms) = p.proof { return ms }; return .max }
    out.cloud.sort { (cloudRank($0), $0.lane.name) < (cloudRank($1), $1.lane.name) }
    return out
}

func gigabytes(_ bytes: Int64) -> String {
    let gb = Double(bytes) / 1e9
    return gb < 10 ? String(format: "%.1f GB", gb) : String(format: "%.0f GB", gb)
}

// MARK: - Measured speed

struct SpeedResult: Codable, Equatable {
    let tokensPerSecond: Double
    let at: Date
}

/// Size is part of the key: a re-downloaded quant under the same name is a different model.
func speedKey(_ source: ModelSource, _ m: ModelEntry) -> String { "\(source)|\(m.name)|\(m.sizeBytes)" }

enum SpeedStore {
    private static let key = "modelSpeeds"
    static func load() -> [String: SpeedResult] {
        guard let d = UserDefaults.standard.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: SpeedResult].self, from: d)) ?? [:]
    }
    static func save(_ s: [String: SpeedResult]) {
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: key) }
    }
}

func parseLlamaSpeed(_ json: [String: Any]) -> Double? {
    let t = json["timings"] as? [String: Any]
    guard let n = (t?["predicted_n"] as? NSNumber)?.intValue, n >= 16,
          let v = (t?["predicted_per_second"] as? NSNumber)?.doubleValue, v > 0 else { return nil }
    return v
}

func parseOllamaSpeed(_ json: [String: Any]) -> Double? {
    guard let n = (json["eval_count"] as? NSNumber)?.doubleValue, n >= 16,
          let ns = (json["eval_duration"] as? NSNumber)?.doubleValue, ns > 0 else { return nil }
    return n / ns * 1e9
}

private let SPEED_PROMPT = "Write a Swift function that merges two sorted arrays, then explain how it works step by step."

/// Writes 96 tokens with the model and returns its own timing. Blocks; call it off the main thread.
func measureSpeed(_ source: ModelSource, _ m: ModelEntry) -> Double? {
    switch source {
    case .lcp:
        return requestJSON("http://127.0.0.1:\(LCP_PORT)/completion",
                           body: ["prompt": SPEED_PROMPT, "n_predict": 96, "ignore_eos": true, "cache_prompt": false],
                           timeout: 120).flatMap(parseLlamaSpeed)
    case .ollama:
        return requestJSON(OLLAMA_HOST + "/api/generate",
                           body: ["model": m.name, "prompt": SPEED_PROMPT, "stream": false, "options": ["num_predict": 96]],
                           timeout: 180).flatMap(parseOllamaSpeed)
    case .hf: return nil
    }
}

// MARK: - Ollama details

/// Models Ollama holds in memory right now.
func fetchOllamaLoaded() -> [OllamaLoaded] {
    let models = requestJSON(OLLAMA_HOST + "/api/ps", timeout: 1.5)?["models"] as? [[String: Any]] ?? []
    return models.compactMap { m in
        (m["name"] as? String).map { OllamaLoaded(name: $0, bytes: (m["size"] as? NSNumber)?.int64Value ?? 0) }
    }
}

func fetchOllamaCapabilities(_ name: String) -> [String]? {
    requestJSON(OLLAMA_HOST + "/api/show", body: ["model": name], timeout: 3)?["capabilities"] as? [String]
}

func unloadOllamaModel(_ name: String) {
    _ = requestJSON(OLLAMA_HOST + "/api/generate", body: ["model": name, "keep_alive": 0], timeout: 10)
}

/// GET, or POST when there is a body. nil unless a 200 with a JSON object came back.
/// Blocks; call it off the main thread.
func requestJSON(_ url: String, body: [String: Any]? = nil, timeout: TimeInterval) -> [String: Any]? {
    guard let u = URL(string: url) else { return nil }
    var request = URLRequest(url: u)
    request.timeoutInterval = timeout
    if let body {
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    }
    let semaphore = DispatchSemaphore(value: 0)
    var out: [String: Any]?
    URLSession.shared.dataTask(with: request) { data, response, _ in
        if let data, (response as? HTTPURLResponse)?.statusCode == 200 {
            out = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        semaphore.signal()
    }.resume()
    semaphore.wait()   // the request's own timeout always completes the task
    return out
}
