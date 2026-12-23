import Darwin
import Foundation

// What the llama-server on LCP_PORT is really doing. A live pid only proves the process exists:
// the model can still be loading for a minute. So: the pid must belong to llama-server, and
// "running" means /health said 200.

struct LcpProbe: Equatable {
    enum Phase: Equatable {
        case absent         // no llama-server behind the pidfile
        case loading        // /health answers, but not with 200 yet
        case unresponsive   // the process is alive and /health didn't answer
        case ready          // /health said 200
    }
    let phase: Phase
    /// The model the live process was started with, whoever started it (the app or `lcp`).
    let modelPath: String?
}

/// The state to show after a probe. An error stays until the next action; a server that vanishes
/// while loading is a failure, one that vanishes after running was stopped by someone.
func nextLcpState(_ current: ServerState, _ phase: LcpProbe.Phase, exitReason: () -> String) -> ServerState {
    switch phase {
    case .ready: return .running
    case .loading: return .starting
    case .unresponsive: return current == .running ? .running : .starting   // busy is not restarting
    case .absent:
        switch current {
        case .error: return current
        case .starting: return .error(exitReason())
        case .running, .stopped: return .stopped
        }
    }
}

/// Blocks for up to about a second; call it off the main thread.
func probeLcp() -> LcpProbe {
    guard let pid = lcpServerPid() else { return LcpProbe(phase: .absent, modelPath: nil) }
    let model = modelArgument(processArguments(pid))
    let phase: LcpProbe.Phase
    switch httpStatus("http://127.0.0.1:\(LCP_PORT)/health", timeout: 1.0) {
    case 200: phase = .ready
    case 0: phase = .unresponsive
    default: phase = .loading
    }
    return LcpProbe(phase: phase, modelPath: model)
}

/// HTTP status of a GET, 0 when nothing answered. Blocks; call it off the main thread.
private func httpStatus(_ url: String, timeout: TimeInterval) -> Int {
    guard let u = URL(string: url) else { return 0 }
    var request = URLRequest(url: u)
    request.timeoutInterval = timeout
    let semaphore = DispatchSemaphore(value: 0)
    var code = 0
    let task = URLSession.shared.dataTask(with: request) { _, response, _ in
        code = (response as? HTTPURLResponse)?.statusCode ?? 0
        semaphore.signal()
    }
    task.resume()
    semaphore.wait()   // the request's own timeout always completes the task
    return code
}

// MARK: - Process identity

/// argv of a live process, [] when it is gone or not ours to read.
func processArguments(_ pid: Int32) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
    return parseProcArgs(Array(buffer.prefix(size)))
}

/// KERN_PROCARGS2 layout: argc (Int32), exec path, NUL padding, then argc NUL-terminated strings.
func parseProcArgs(_ bytes: [UInt8]) -> [String] {
    guard bytes.count > 4 else { return [] }
    let argc = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
    var i = 4
    while i < bytes.count, bytes[i] != 0 { i += 1 }
    while i < bytes.count, bytes[i] == 0 { i += 1 }
    var out: [String] = []
    while out.count < argc, i < bytes.count {
        let start = i
        while i < bytes.count, bytes[i] != 0 { i += 1 }
        out.append(String(decoding: bytes[start..<i], as: UTF8.self))
        i += 1
    }
    return out
}

/// True when argv is llama-server, directly or through an interpreter. Pids get reused, so a
/// stale pidfile must never make Stop kill something else.
func isLlamaServer(_ argv: [String], serverPath: String) -> Bool {
    let names: Set<String> = ["llama-server", (serverPath as NSString).lastPathComponent]
    return argv.prefix(2).contains { names.contains(($0 as NSString).lastPathComponent) }
}

func modelArgument(_ argv: [String]) -> String? {
    for (i, a) in argv.enumerated() {
        if (a == "--model" || a == "-m"), i + 1 < argv.count { return argv[i + 1] }
        if a.hasPrefix("--model=") { return String(a.dropFirst("--model=".count)) }
    }
    return nil
}

/// The context the running server was started with, so Claude Code compacts before it overflows.
func llamaContextSize() -> Int? {
    guard let pid = lcpServerPid() else { return nil }
    let argv = processArguments(pid)
    for (i, a) in argv.enumerated() where (a == "--ctx-size" || a == "-c") && i + 1 < argv.count { return Int(argv[i + 1]) }
    return nil
}

/// The first error in a server log, without its timestamp and source prefix. The first one is the
/// cause; the lines after it only repeat that loading failed.
func firstErrorLine(_ log: String) -> String? {
    let lines = log.split(separator: "\n").map(String.init)
    let prefix = #"^[\d.]+ E (?:\w+\s+)?\S+:\s+"#   // "0.00.047.679 E gguf_init_from_reader: "
    if let line = lines.first(where: { $0.range(of: prefix, options: .regularExpression) != nil }) {
        return String(line.replacingOccurrences(of: prefix, with: "", options: .regularExpression).prefix(160))
    }
    return lines.first { $0.lowercased().contains("error") || $0.lowercased().contains("failed") }
        .map { String($0.trimmingCharacters(in: .whitespaces).prefix(160)) }
}

func lcpExitReason() -> String {
    let base = "llama-server exited before the model loaded"
    guard let h = FileHandle(forReadingAtPath: LCP_LOG_PATH) else { return base }
    defer { try? h.close() }
    // Each start truncates the log, so the head of the file belongs to this attempt.
    let head = String(decoding: (try? h.read(upToCount: 262_144)) ?? Data(), as: UTF8.self)
    return firstErrorLine(head).map { "\(base): \($0)" } ?? base
}

// MARK: - Directory sizes

/// Walking a multi-GB cache on every 1.5 s tick is waste: remember each size for a while.
final class DirectorySizeCache {
    static let shared = DirectorySizeCache()
    private let ttl: TimeInterval
    private let measure: (String) -> Int64
    private var entries: [String: (size: Int64, at: Date)] = [:]
    private let lock = NSLock()

    init(ttl: TimeInterval = 300, measure: @escaping (String) -> Int64 = directorySize) {
        self.ttl = ttl
        self.measure = measure
    }

    func size(_ path: String, now: Date = Date()) -> Int64 {
        lock.lock()
        let hit = entries[path]
        lock.unlock()
        if let hit, now.timeIntervalSince(hit.at) < ttl { return hit.size }
        let size = measure(path)
        lock.lock()
        entries[path] = (size, now)
        lock.unlock()
        return size
    }

    func clear() {
        lock.lock()
        entries = [:]
        lock.unlock()
    }
}
