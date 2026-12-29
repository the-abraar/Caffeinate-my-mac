import Foundation

/// Pure: what is working right now, from a process list and transcript write times.
/// Labels are "Claude Code", "Codex" and build/test tools run by them ("swift build", "npm test").
enum AgentDetector {
    struct Proc: Equatable {
        let pid: Int32, ppid: Int32, cpu: Double, args: String
    }

    static let busyCPU = 5.0             // % across an agent's whole process tree
    static let recentWrite: TimeInterval = 120

    /// Parses `ps -axo pid=,ppid=,%cpu=,args=`.
    static func parse(_ ps: String) -> [Proc] {
        ps.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, let pid = Int32(f[0]), let ppid = Int32(f[1]), let cpu = Double(f[2]) else { return nil }
            return Proc(pid: pid, ppid: ppid, cpu: cpu, args: String(f[3]))
        }
    }

    private static func words(_ args: String) -> [String] {
        args.split(separator: " ").map { String($0.split(separator: "/").last ?? "") }
    }

    /// "Claude Code" for `claude ...` or `node .../claude ...`, "Codex" likewise, else nil.
    static func agent(_ args: String) -> String? {
        let w = words(args)
        guard let first = w.first else { return nil }
        switch (first == "node" || first == "bun") && w.count > 1 ? w[1] : first {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        default: return nil
        }
    }

    /// A build or test command worth staying awake for, e.g. "swift build", "npm test", "flutter test".
    static func tool(_ args: String) -> String? {
        let w = words(args)
        for (i, word) in w.enumerated() {
            let next = i + 1 < w.count ? w[i + 1] : ""
            switch word {
            case "npm", "pnpm", "yarn":
                if next == "test" || (next == "run" && i + 2 < w.count && w[i + 2] == "test") { return "\(word) test" }
            case "swift":
                if next == "build" || next == "test" { return "swift \(next)" }
            case "swift-build": return "swift build"
            case "swift-test": return "swift test"
            case "flutter": return next.isEmpty || next.hasPrefix("-") ? "flutter" : "flutter \(next)"
            case "xcodebuild": return "xcodebuild"
            default: continue
            }
        }
        return nil
    }

    /// An agent counts while its process tree uses CPU or runs a build/test tool, so an idle
    /// `claude` prompt left open overnight doesn't keep the Mac awake. Tools only count inside an
    /// agent's tree, so an IDE's own `flutter` daemon doesn't either.
    /// shortcut: any tool child counts, however short-lived; add a minimum age if builds flap.
    static func active(_ procs: [Proc], transcripts: [(agent: String, modified: Date)] = [], now: Date = Date()) -> Set<String> {
        var children: [Int32: [Proc]] = [:]
        for p in procs { children[p.ppid, default: []].append(p) }
        var out = Set<String>()
        var seen = Set<Int32>()  // a subagent's tree is counted once
        for root in procs {
            guard let name = agent(root.args), !seen.contains(root.pid) else { continue }
            var cpu = 0.0
            var tools = Set<String>()
            var stack = [root]
            while let p = stack.popLast() {
                guard seen.insert(p.pid).inserted else { continue }
                cpu += p.cpu
                if p.pid != root.pid, agent(p.args) == nil, let t = tool(p.args) { tools.insert(t) }
                stack += children[p.pid] ?? []
            }
            if cpu >= busyCPU || !tools.isEmpty { out.insert(name) }
            out.formUnion(tools)
        }
        for t in transcripts where now.timeIntervalSince(t.modified) < recentWrite { out.insert(t.agent) }
        return out
    }
}

/// Pure: turns successive `AgentDetector.active` results into "awake since" times and a release time.
struct AgentAwakeTracker {
    /// A label that drops out for less than this keeps its start time (CPU dips between polls).
    static let gap: TimeInterval = 120

    private(set) var since: [String: Date] = [:]
    private(set) var lastSeen: [String: Date] = [:]
    private(set) var lastActivity: Date?

    mutating func update(_ active: Set<String>, now: Date) {
        for label in active {
            if since[label] == nil || now.timeIntervalSince(lastSeen[label] ?? .distantPast) > Self.gap { since[label] = now }
            lastSeen[label] = now
        }
        if !active.isEmpty { lastActivity = now }
    }

    /// The assertion is held until `idle` seconds after the last activity.
    func releaseDate(idle: TimeInterval) -> Date? { lastActivity?.addingTimeInterval(idle) }

    func holds(now: Date, idle: TimeInterval) -> Bool { releaseDate(idle: idle).map { now < $0 } ?? false }

    /// What keeps it awake now and for how long, longest first. Only labels seen within `gap`.
    func reasons(now: Date) -> [(label: String, seconds: Int)] {
        since.filter { now.timeIntervalSince(lastSeen[$0.key] ?? .distantPast) <= Self.gap }
            .map { ($0.key, Int(now.timeIntervalSince($0.value))) }
            .sorted { $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.label < $1.label }
    }
}
