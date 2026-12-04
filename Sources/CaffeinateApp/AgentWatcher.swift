import Foundation
import CoreServices

/// Notices Claude Code and Codex working: a transcript (.jsonl) write, or CPU or a build/test
/// tool in an agent's process tree (AgentDetector). The process check covers long tool calls that
/// write nothing until done.
final class AgentWatcher {
    static let grace: TimeInterval = 120  // counts as working if active this recently

    private(set) var lastActivity: Date?
    /// Labels from the last poll (see AgentDetector), e.g. ["Claude Code", "swift build"].
    private(set) var active: Set<String> = []
    var onActivity: (() -> Void)?
    var onPoll: ((Set<String>) -> Void)?
    private var stream: FSEventStreamRef?
    private var timer: Timer?

    var isWorking: Bool { lastActivity.map { Date().timeIntervalSince($0) < Self.grace } ?? false }

    deinit { stop() }

    /// Every Claude config dir (~/.claude, ~/.claude-work, ...) plus Codex.
    static func transcriptRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        let claude = names.filter { $0.hasPrefix(".claude") }.map { "\(home.path)/\($0)/projects" }
        return (claude + ["\(home.path)/.codex/sessions"]).filter { FileManager.default.fileExists(atPath: $0) }.sorted()
    }

    /// Write times of every transcript under `roots` (read-only stat, never opened).
    static func transcriptTimes(roots: [String]) -> [(agent: String, modified: Date)] {
        roots.flatMap { root -> [(agent: String, modified: Date)] in
            let agent = root.contains("/.codex/") ? "Codex" : "Claude Code"
            let files = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.contentModificationDateKey])
            return (files?.allObjects as? [URL] ?? []).compactMap { url in
                guard url.pathExtension == "jsonl",
                      let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
                return (agent, date)
            }
        }
    }

    func start() {
        guard timer == nil else { return }
        startStream()
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.poll() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
    }

    private func mark() {
        lastActivity = Date()
        onActivity?()
    }

    private func poll() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let procs = AgentDetector.parse(LidControl.run("/bin/ps", ["-axwwo", "pid=,ppid=,%cpu=,args="]).output)
            let found = AgentDetector.active(procs, transcripts: Self.transcriptTimes(roots: Self.transcriptRoots()))
            DispatchQueue.main.async {
                guard let self else { return }
                self.active = found
                if !found.isEmpty { self.mark() }
                self.onPoll?(found)
            }
        }
    }

    private func startStream() {
        let roots = Self.transcriptRoots()
        guard !roots.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info, let list = unsafeBitCast(paths, to: NSArray.self) as? [String],
                  list.contains(where: { $0.hasSuffix(".jsonl") }) else { return }
            Unmanaged<AgentWatcher>.fromOpaque(info).takeUnretainedValue().mark()
        }
        stream = FSEventStreamCreate(
            nil, callback, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }
}
