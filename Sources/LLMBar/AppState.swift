import Foundation
import Combine

enum ServerState: Equatable {
    case stopped
    case starting
    case running
    case error(String)
}

@MainActor
final class AppState: ObservableObject {
    @Published var lcpModels: [ModelEntry] = []
    @Published var lcpState: ServerState = .stopped
    @Published var lcpActiveModelPath: String? = nil

    @Published var ollamaModels: [ModelEntry] = []
    @Published var ollamaAppState: ServerState = .stopped
    /// False when Ollama.app is up but its API didn't answer the last listing.
    @Published var ollamaAnswering = true
    /// Launching an app returns before the process shows up; until then "starting" must not read as stopped.
    private var ollamaStartDeadline: Date? = nil

    @Published var hfModels: [ModelEntry] = []

    // The Ready screen's own facts; the list itself is derived from these plus the sections below.
    @Published var ollamaLoaded: [OllamaLoaded] = []
    @Published var ollamaCapabilities: [String: [String]] = [:]
    /// Rounded to half a GB, so normal memory jitter doesn't redraw the popover every tick.
    @Published var availableMemory: Int64 = 0
    @Published var speeds: [String: SpeedResult] = SpeedStore.load()
    @Published var speedTesting: String? = nil
    @Published var speedError: String? = nil

    var readyList: ReadyList {
        buildReady(ReadyInput(
            lcpModels: lcpModels, lcpState: lcpState, lcpActivePath: lcpActiveModelPath,
            ollamaModels: ollamaModels, ollamaLoaded: ollamaLoaded, ollamaCapabilities: ollamaCapabilities,
            available: availableMemory, speeds: speeds,
            lanes: lanes.filter { AppSettings.shared.shows(group: $0.group) }, laneStatus: laneStatus,
            probedAt: laneProbedAt.flatMap { ISO8601DateFormatter().date(from: $0) },
            checkedAt: Dictionary(providers.compactMap { p in providerChecks[p.id].map { (p.name, $0.at) } }, uniquingKeysWith: { a, _ in a })))
    }

    /// Bumped by every start and stop, so a probe that began before the action can't overwrite it.
    private var lcpEpoch = 0
    /// True from the click until llama-server is spawned; there is no pid to probe yet.
    private var lcpLaunching = false
    private var inFlight: Set<String> = []

    /// Providers added in Settings; they join `lanes` and `laneStatus` next to the shell config's.
    @Published private(set) var providers: [CloudProvider] = ProviderStore.load()
    @Published private(set) var providerChecks: [String: ProviderCheck] = ProviderStore.loadChecks()
    @Published private(set) var checkingProviders: Set<String> = []

    // What this Mac has. Optimistic until looked at, so nothing flashes a warning on open.
    @Published var claudeInstalled = true
    @Published var ollamaIsInstalled = true
    @Published var worktreesAvailable = FileManager.default.isReadableFile(atPath: WTR_SCRIPT)
    /// A local model to open in Claude Code as soon as llama-server is ready.
    @Published private(set) var openWhenReady: String? = nil
    private var openTimer: Timer?

    @Published var lanes: [LaneEntry] = []
    @Published var laneStatus: [String: LaneStatus] = [:]
    @Published var laneProbedAt: String? = nil
    @Published var laneProbeRunning = false
    @Published var laneProbeAvailable = FileManager.default.isReadableFile(atPath: LANE_PROBE_PATH)

    // Worktrees: refreshed in the background on their own timer, never in the 1.5 s popover poll.
    @Published var worktreeRows: [WorktreeRow] = []
    @Published var worktreeError: String? = nil
    @Published var worktreeLoading = false
    @Published var worktreesLoadedAt: Date? = nil
    @Published var worktreeSizesAt: Date? = nil
    /// Last 14 days of samples (see History.swift); drives the Agents timeline and the trend.
    @Published var worktreeHistory: [HistorySample] = []
    private var worktreeTimer: Timer?
    private var worktreeTicks = 0
    /// Slow fields (--sizes, --audit) from the last deep pass, keyed by worktree path.
    private var deepFields: [String: WorktreeRow] = [:]
    var onWorktreesChanged: (() -> Void)?

    var worktreeRepos: [WorktreeRepo] { groupWorktrees(worktreeRows) }
    var worktreeReadyCount: Int { worktreeRows.filter(\.isReady).count }

    private var pollTimer: Timer?

    /// Everything here touches the disk or the network, so it all runs off the main thread, each
    /// source on its own: a slow Ollama can't hold up the llama-server status.
    func refresh() {
        refreshLcp()
        refreshOllama()
        offMain("memory", availableMemoryBytes) { [weak self] in
            // Down, never up: the list must not promise memory that isn't there.
            self?.set(\.availableMemory, $0 / 500_000_000 * 500_000_000)
        }
        offMain("hf", fetchHfCacheModels) { [weak self] in self?.set(\.hfModels, $0) }
        offMain("lanes", { (parseLanes(), loadLaneStatus()) }) { [weak self] lanes, doc in
            self?.applyLanes(lanes, doc)
        }
        offMain("installed", { (claudeCodeInstalled(), ollamaInstalled(), FileManager.default.isReadableFile(atPath: WTR_SCRIPT)) }) { [weak self] claude, ollama, worktrees in
            self?.set(\.claudeInstalled, claude)
            self?.set(\.ollamaIsInstalled, ollama)
            self?.set(\.worktreesAvailable, worktrees)
        }
    }

    /// The Refresh button: also re-measures cached sizes and clears an old llama-server error.
    func refreshNow() {
        DirectorySizeCache.shared.clear()
        DiscoveredGgufs.shared.clear()
        if case .error = lcpState { lcpState = .stopped }
        refresh()
    }

    /// Runs `work` in the background and `apply` on the main actor. A source still busy from the
    /// last tick is skipped, so slow work never piles up.
    private func offMain<T>(_ key: String, _ work: @escaping () -> T, _ apply: @escaping @MainActor (T) -> Void) {
        guard inFlight.insert(key).inserted else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            DispatchQueue.main.async {
                self.inFlight.remove(key)
                apply(result)
            }
        }
    }

    /// Publishes only real changes, so an idle popover isn't redrawn every tick.
    private func set<V: Equatable>(_ key: ReferenceWritableKeyPath<AppState, V>, _ value: V) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    private func refreshLcp() {
        let epoch = lcpEpoch
        offMain("lcp", { (fetchLcpModels(), probeLcp()) }) { [weak self] models, probe in
            guard let self else { return }
            self.set(\.lcpModels, models)
            guard epoch == self.lcpEpoch, !self.lcpLaunching else { return }
            self.set(\.lcpState, nextLcpState(self.lcpState, probe.phase, exitReason: lcpExitReason))
            self.set(\.lcpActiveModelPath, probe.modelPath.map { live in
                // The same file can be named through a symlinked models folder.
                let real = (live as NSString).resolvingSymlinksInPath
                return models.first { ($0.path as NSString?)?.resolvingSymlinksInPath == real }?.path ?? live
            })
        }
    }

    private func refreshOllama() {
        guard ollamaAppRunning() else {
            set(\.ollamaModels, [])
            set(\.ollamaLoaded, [])
            if case .starting = ollamaAppState, let deadline = ollamaStartDeadline, Date() < deadline { return }
            set(\.ollamaAppState, .stopped)
            return
        }
        ollamaStartDeadline = nil
        set(\.ollamaAppState, .running)
        offMain("ollama", fetchOllamaModels) { [weak self] models in
            guard let self, self.ollamaAppState == .running else { return }
            self.set(\.ollamaAnswering, models != nil)
            if let models { self.set(\.ollamaModels, models) }
            if models != nil { self.refreshOllamaDetails() }
        }
    }

    /// What Ollama has loaded, and what each of its models can do (asked once per model).
    private func refreshOllamaDetails() {
        let unknown = ollamaModels.filter { !$0.isCloud && ollamaCapabilities[$0.name] == nil }.map(\.name)
        offMain("ollamaDetails", {
            (fetchOllamaLoaded(), unknown.reduce(into: [String: [String]]()) { $0[$1] = fetchOllamaCapabilities($1) })
        }) { [weak self] loaded, capabilities in
            guard let self else { return }
            self.set(\.ollamaLoaded, loaded)
            if !capabilities.isEmpty { self.ollamaCapabilities.merge(capabilities) { $1 } }
        }
    }

    func testSpeed(_ pick: LocalPick) {
        guard speedTesting == nil else { return }
        speedTesting = pick.id
        speedError = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Ollama loads the model for the test, so look at memory again at the last moment.
            let available = availableMemoryBytes()
            let fits = pick.fit == .loaded || available >= memoryNeeded(pick.model.sizeBytes)
            let speed = fits ? measureSpeed(pick.source, pick.model) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.speedTesting = nil
                if let speed {
                    self.speeds[pick.id] = SpeedResult(tokensPerSecond: speed, at: Date())
                    SpeedStore.save(self.speeds)
                } else {
                    self.speedError = fits ? "Speed test of \(pick.model.name) got no usable answer"
                                           : "\(pick.model.name) no longer fits in free memory"
                }
                self.refresh()
            }
        }
    }

    func unload(_ pick: LocalPick) {
        switch pick.source {
        case .lcp: stopLcp()
        case .ollama:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                unloadOllamaModel(pick.model.name)
                DispatchQueue.main.async { self?.refresh() }
            }
        case .hf: break
        }
    }

    /// Cheap: re-read the lane status cache only (used by the menu-bar badge timer).
    func reloadLaneStatus() {
        applyLanes(shellLanes.isEmpty ? parseLanes() : shellLanes, loadLaneStatus())
    }

    private var shellLanes: [LaneEntry] { lanes.filter { $0.provider == nil } }

    /// Shell-config lanes and Settings providers as one list. Without a status file the old shell
    /// statuses stay, as before.
    private func applyLanes(_ shell: [LaneEntry], _ doc: LaneStatusDoc?) {
        set(\.lanes, shell + providers.map(\.laneEntry))
        var status = doc?.lanes ?? laneStatus
        for p in providers {
            status[p.name] = providerChecks[p.id].map {
                LaneStatus(id: p.name, status: $0.status, http: $0.http, ms: $0.ms, model: p.mainModel,
                           detail: $0.detail, shared_with: nil, kosha_provider: nil)
            }
        }
        set(\.laneStatus, status)
        if let doc { set(\.laneProbedAt, doc.probed_at) }
    }

    // MARK: providers

    /// Saves a new or edited provider, stores its key and checks it. An empty key keeps the stored
    /// one. Returns what went wrong, nil when saved.
    func saveProvider(_ draft: CloudProvider, key rawKey: String) -> String? {
        let p = draft.cleaned
        if let problem = p.problem(takenNames: lanes.filter { $0.provider?.id != p.id }.map(\.name)) { return problem }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.rangeOfCharacter(from: .whitespacesAndNewlines) != nil { return "The key contains spaces or line breaks." }
        let old = providers.first { $0.id == p.id }
        // The stored key belongs to the address it was entered for; a new address needs it again.
        if key.isEmpty, old == nil || old?.baseURL != p.baseURL { return "Paste the API key." }
        if !key.isEmpty, let failure = ProviderKey.save(key, id: p.id, label: p.name) { return failure }
        if let old { laneStatus[old.name] = nil }
        if let i = providers.firstIndex(where: { $0.id == p.id }) { providers[i] = p } else { providers.append(p) }
        providerChecks[p.id] = nil
        persistProviders()
        checkProviders([p])
        return nil
    }

    func removeProvider(_ p: CloudProvider) {
        ProviderKey.delete(p.id)
        providers.removeAll { $0.id == p.id }
        providerChecks[p.id] = nil
        laneStatus[p.name] = nil
        persistProviders()
    }

    private func persistProviders() {
        ProviderStore.save(providers)
        ProviderStore.saveChecks(providerChecks)
        reloadLaneStatus()
    }

    func checkProviders(_ list: [CloudProvider]) {
        for p in list where checkingProviders.insert(p.id).inserted {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = checkProvider(p, key: ProviderKey.read(p.id))
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.checkingProviders.remove(p.id)
                    guard self.providers.contains(p) else { return }   // edited or removed meanwhile
                    self.providerChecks[p.id] = result
                    self.persistProviders()
                    self.onLaneStatusChanged?()
                }
            }
        }
    }

    // MARK: open a local model

    func openLocal(_ m: ModelEntry, source: ModelSource) {
        guard source == .lcp, !opensWithLcp(m) else { return openInClaudeCode(m, source: source) }
        guard let path = m.path, openWhenReady == nil else { return }
        if lcpState == .running, lcpActiveModelPath == path { return launchOnLlamaServer(m) }
        openWhenReady = path
        startLcp(m, replacing: true, contextSize: "65536")   // Claude Code's own prompt already takes about 12k
        // The popover usually closes now and its polling stops, so watch the start from here.
        openTimer?.invalidate()
        openTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.continueOpening(m) }
        }
    }

    private func continueOpening(_ m: ModelEntry) {
        switch lcpState {
        case .running where lcpActiveModelPath == m.path && !lcpLaunching:
            endOpening()
            launchOnLlamaServer(m)
        case .error, .stopped: if !lcpLaunching { endOpening() }
        default: refreshLcp()
        }
    }

    private func endOpening() {
        openTimer?.invalidate()
        openTimer = nil
        openWhenReady = nil
    }

    private func launchOnLlamaServer(_ m: ModelEntry) {
        let name = m.name.replacingOccurrences(of: ".gguf", with: "")
        openClaudeCode(script: claudeLaunchScript(baseURL: "http://127.0.0.1:\(LCP_PORT)", mainModel: name, fastModel: name,
                                                  keychainID: nil, contextTokens: llamaContextSize()), name: "local")
    }

    /// Lanes (among the shown groups) whose status needs a human: auth, balance, down, error.
    var laneAttentionCount: Int {
        lanes.filter { AppSettings.shared.shows(group: $0.group) }
            .filter { ["auth", "balance", "down", "error"].contains(laneStatus[$0.name]?.status ?? "") }
            .count
    }

    /// Re-probes every lane (5–10 s, network) and reloads the cache.
    func refreshLanes() {
        guard !laneProbeRunning else { return }
        checkProviders(providers)
        guard laneProbeAvailable else { return }
        laneProbeRunning = true
        runLaneProbe { [weak self] _ in
            guard let self else { return }
            self.laneProbeRunning = false
            self.reloadLaneStatus()
            self.onLaneStatusChanged?()
        }
    }

    /// Set by the app delegate to update the menu-bar badge.
    var onLaneStatusChanged: (() -> Void)?

    /// Called once when the popover opens; polls a few times while a server
    /// is mid-startup so the UI flips from "starting…" to "running" without
    /// the user having to close and reopen the popover.
    func startPolling() {
        refresh()
        // A provider's last answer goes stale; look again at most once a day, when the popover opens.
        checkProviders(providers.filter { p in providerChecks[p.id].map { Date().timeIntervalSince($0.at) > 86_400 } ?? true })
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: worktrees

    /// Starts the background timer; the first tick is a deep pass so sizes appear early.
    func restartWorktreeTimer() {
        worktreeTimer?.invalidate()
        guard AppSettings.shared.showWorktrees else { return }
        let minutes = max(1, AppSettings.shared.worktreeRefreshMinutes)
        worktreeTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.worktreeTick() }
        }
        worktreeTimer?.tolerance = 30
        if worktreesLoadedAt == nil { refreshWorktrees(deep: true) }
    }

    private func worktreeTick() {
        worktreeTicks += 1
        refreshWorktrees(deep: worktreeTicks % 6 == 0)
    }

    /// Popover opened: refresh the fast listing if it is more than a minute old.
    func refreshWorktreesIfStale() {
        guard AppSettings.shared.showWorktrees else { return }
        if let at = worktreesLoadedAt, Date().timeIntervalSince(at) < 60 { return }
        refreshWorktrees(deep: false)
    }

    func refreshWorktrees(deep: Bool) {
        guard !worktreeLoading else { return }
        worktreeLoading = true
        loadWorktrees(deep: deep) { [weak self] result in
            guard let self else { return }
            self.worktreeLoading = false
            switch result {
            case .success(let rows):
                if deep {
                    self.deepFields = Dictionary(rows.map { ($0.worktree, $0) }, uniquingKeysWith: { a, _ in a })
                    self.worktreeSizesAt = Date()
                }
                self.worktreeRows = rows.map { self.withDeepFields($0) }
                WorktreeHistory.record(self.worktreeRows)
                self.worktreeHistory = WorktreeHistory.load(since: Date().addingTimeInterval(-Double(WorktreeHistory.keepDays) * 86400))
                self.worktreeError = nil
                self.worktreesLoadedAt = Date()
            case .failure(let e):
                self.worktreeError = e.description
            }
            self.onWorktreesChanged?()
        }
    }

    /// A fast row carries no size or verdict; reuse the last deep pass's values for the same path.
    private func withDeepFields(_ r: WorktreeRow) -> WorktreeRow {
        guard r.size_bytes == nil, let d = deepFields[r.worktree] else { return r }
        return WorktreeRow(name: r.name, worktree: r.worktree, repo: r.repo, repo_name: r.repo_name, branch: r.branch,
                           base: r.base, agents: r.agents, last_build: r.last_build, purpose: r.purpose, task: r.task,
                           status: r.status, verdict: r.verdict ?? d.verdict, main_checkout: r.main_checkout, origin: r.origin, advice: r.advice,
                           head_ts: r.head_ts, against: r.against, fetched_ts: r.fetched_ts, ahead: r.ahead, behind: r.behind,
                           dirty: r.dirty, live: r.live, idle_days: r.idle_days, agents_live: r.agents_live,
                           size_bytes: d.size_bytes, build_bytes: d.build_bytes)
    }

    func startLcp(_ model: ModelEntry, replacing: Bool = false, contextSize: String = LCP_CTX_SIZE) {
        guard let path = model.path, !lcpLaunching else { return }
        lcpEpoch += 1
        lcpLaunching = true
        lcpState = .starting
        lcpActiveModelPath = path
        let bytes = model.sizeBytes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if replacing { stopLcpServerAndWait() }
            let result = startLcpServer(modelPath: path, modelBytes: bytes, contextSize: contextSize)
            DispatchQueue.main.async {
                guard let self else { return }
                self.lcpLaunching = false
                switch result {
                case .started, .alreadyRunning:
                    self.refreshLcp()   // the probe says when it is ready, and which model is really live
                case .binaryMissing:
                    self.failLcpStart("llama-server not found at \(LCP_SERVER_PATH)")
                case .insufficientMemory(let availableGB, let neededGB):
                    self.failLcpStart(String(format: "needs ~%.1f GB free, only %.1f GB available", neededGB, availableGB))
                case .failed(let msg):
                    self.failLcpStart(msg)
                }
            }
        }
    }

    private func failLcpStart(_ message: String) {
        lcpState = .error(message)
        lcpActiveModelPath = nil
    }

    func stopLcp() {
        lcpEpoch += 1
        stopLcpServer()
        lcpState = .stopped
        lcpActiveModelPath = nil
    }

    func startOllama() {
        ollamaStartDeadline = Date().addingTimeInterval(20)
        ollamaAppState = .starting
        startOllamaApp()
    }

    func stopOllama() {
        stopOllamaApp()
        ollamaAppState = .stopped
    }
}
