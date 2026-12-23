import SwiftUI

/// The first screen: every model that can drive Claude Code right now, local and cloud.
struct ReadyTab: View {
    @ObservedObject var state: AppState
    @State private var showNotNow = false

    var body: some View {
        let list = state.readyList
        SectionBlock(badge: "badge-lcp", title: "On this Mac", trailing: memoryText) {
            if case .error(let why) = state.lcpState { EmptyRow(text: why) }
            if let why = state.speedError { EmptyRow(text: why) }
            if !state.claudeInstalled {
                StepRow(text: "Claude Code isn't installed", button: "How to install") { open("https://code.claude.com/docs") }
            }
            if list.local.isEmpty {
                if state.ollamaIsInstalled {
                    if state.ollamaAppState != .stopped { EmptyRow(text: "No local models yet. Try `ollama pull qwen3.5:9b`.") }
                } else {
                    StepRow(text: "Ollama is the easy way to get local models", button: "Get Ollama") { open("https://ollama.com/download") }
                }
                StepRow(text: "Have .gguf files already?", button: "Choose folder") { AppWindows.showSettings(state: state, pane: .models) }
            }
            else { Rows(list.local) { LocalPickRow(pick: $0, state: state) } }
            if state.ollamaIsInstalled, state.ollamaAppState == .stopped {
                StepRow(text: "Ollama isn't running", button: "Start") { state.startOllama() }
            }
        }
        SectionBlock(badge: "badge-cloud", title: "Cloud", trailing: checkedText) {
            if state.laneProbeAvailable || !state.providers.isEmpty {
                HStack {
                    Text("\(answered(list)) answered, \(list.cloud.count - answered(list)) with a working key")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    if state.laneProbeRunning || !state.checkingProviders.isEmpty { ProgressView().controlSize(.mini) }
                    else {
                        Button("Check now") { state.refreshLanes() }.controlSize(.small)
                            .help("Sends one 8-token request per provider key")
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 4)
            }
            if !list.cloud.isEmpty { Rows(list.cloud) { CloudPickRow(pick: $0) } }
            else if !state.lanes.isEmpty { EmptyRow(text: "No cloud model has answered recently") }
            StepRow(text: state.lanes.isEmpty ? "Use DeepSeek, Kimi, OpenRouter and others in Claude Code" : "Another provider?",
                    button: "Add provider") { AppWindows.showSettings(state: state, pane: .lanes) }
        }
        if !list.notNow.isEmpty {
            Button(action: { showNotNow.toggle() }) {
                HStack(spacing: 6) {
                    Image(systemName: showNotNow ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold)).frame(width: 10)
                    Text("\(list.notNow.count) not ready").font(.subheadline)
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showNotNow {
                Rows(list.notNow) { item in
                    HStack(spacing: 8) {
                        TruncatedName(text: item.name, font: .subheadline)
                        Spacer(minLength: 6)
                        Text(item.reason).font(.footnote).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    }
                }
            }
        }
    }

    private func open(_ url: String) { if let u = URL(string: url) { NSWorkspace.shared.open(u) } }

    private var checkedText: String {
        let iso = state.laneProbedAt ?? state.providerChecks.values.map(\.at).max().map { ISO8601DateFormatter().string(from: $0) }
        return iso.map { "checked \(relativeAge($0))" } ?? ""
    }
    private var memoryText: String {
        state.availableMemory > 0 ? "\(gigabytes(state.availableMemory)) free" : ""
    }
    private func answered(_ l: ReadyList) -> Int {
        l.cloud.filter { if case .answered = $0.proof { return true }; return false }.count
    }
}

/// Something missing, and the one button that gets it.
private struct StepRow: View {
    let text: String
    let button: String
    let action: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button(button, action: action).controlSize(.small).fixedSize()
        }
        .padding(.horizontal, 16).padding(.vertical, 5)
    }
}

private struct LocalPickRow: View {
    let pick: LocalPick
    @ObservedObject var state: AppState

    private var testing: Bool { state.speedTesting == pick.id }
    /// llama-server has to be up to be timed; Ollama loads the model by itself.
    private var canTest: Bool { pick.fit == .loaded || (pick.source == .ollama && !isShort) }

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(color: color)
            VStack(alignment: .leading, spacing: 1) {
                TruncatedName(text: pick.model.name.replacingOccurrences(of: ".gguf", with: ""), font: .body.weight(.medium))
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            if testing {
                ProgressView().controlSize(.mini)
            } else {
                if let s = pick.speed {
                    Text("\(s.tokensPerSecond, specifier: s.tokensPerSecond < 10 ? "%.1f" : "%.0f") tok/s")
                        .font(.footnote).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
                if canTest {
                    Button(action: { state.testSpeed(pick) }) { Image(systemName: "gauge.with.needle").font(.footnote) }
                        .buttonStyle(.borderless)
                        .disabled(state.speedTesting != nil)
                        .help(pick.speed == nil ? "Test speed (writes 96 tokens)" : "Test speed again")
                }
            }
            if pick.fit == .loaded || pick.fit == .loading {
                Button(action: { state.unload(pick) }) { Image(systemName: "stop.fill").font(.footnote) }
                    .buttonStyle(.borderless)
                    .help(pick.fit == .loaded ? "Unload and free its memory" : "Cancel loading")
            }
            if !isShort {
                Button(action: { state.openLocal(pick.model, source: pick.source) }) { Image(systemName: "terminal").font(.footnote) }
                    .buttonStyle(.borderless)
                    .disabled(testing || pick.fit == .loading || state.openWhenReady != nil)
                    .help("Open in Claude Code")
            }
        }
        .opacity(isShort ? 0.6 : 1)
    }

    private var isShort: Bool { if case .short = pick.fit { return true }; return false }

    private var color: Color {
        switch pick.fit {
        case .loaded: return .green
        case .loading, .tight: return .yellow
        case .fits, .short: return .secondary.opacity(0.4)
        }
    }
    private var detail: String {
        let where_ = pick.source == .ollama ? "Ollama" : "llama.cpp"
        let size = byteFormatter.string(fromByteCount: pick.model.sizeBytes)
        switch pick.fit {
        case .loaded: return "loaded · \(size) · \(where_)"
        case .loading: return (state.openWhenReady == pick.model.path ? "loading, then opens Claude Code ·" : "loading… ·") + " \(size) · \(where_)"
        case .fits: return "fits · \(size) · \(where_)"
        case .tight: return "tight fit · \(size) · \(where_)"
        case .short(let bytes): return "needs \(gigabytes(bytes)) more free memory · \(size)"
        }
    }
}

private struct CloudPickRow: View {
    let pick: CloudPick

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(color: isAnswered ? .green : .secondary.opacity(0.4))
            VStack(alignment: .leading, spacing: 1) {
                TruncatedName(text: pick.lane.name, font: .body.weight(.medium), mode: .tail)
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 6)
            Text(proofText).font(.footnote).monospacedDigit().foregroundStyle(.secondary).fixedSize().help(proofHelp)
            Button(action: { launchLane(pick.lane) }) { Image(systemName: "terminal").font(.footnote) }
                .buttonStyle(.borderless)
                .help("Open in Claude Code")
        }
    }

    private var isAnswered: Bool { if case .answered = pick.proof { return true }; return false }
    private var proofText: String {
        switch pick.proof {
        case .answered(let ms): return String(format: "%.1f s", Double(ms) / 1000)
        case .keyWorks: return "key works"
        case .failed(let why): return why
        case .unchecked: return "not checked"
        }
    }
    private var detail: String {
        pick.lane.description.replacingOccurrences(of: #"\s{2,}"#, with: " · ", options: .regularExpression)
    }
    private var proofHelp: String {
        switch pick.proof {
        case .answered: return pick.testedModel.map { "\($0) answered the last check in this time" } ?? ""
        case .keyWorks(let other?): return "Same key as \(other), which answered. This model itself wasn't tested."
        case .keyWorks(nil): return "The provider accepted the key. The model itself wasn't tested."
        case .failed, .unchecked: return ""
        }
    }
}
