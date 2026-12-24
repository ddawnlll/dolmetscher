import Foundation

public struct ProcessEntry: Equatable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let command: String

    public init(pid: Int32, ppid: Int32, command: String) {
        self.pid = pid
        self.ppid = ppid
        self.command = command
    }
}

public struct DiscordProcessInfo: Equatable, Sendable {
    public let rootPid: Int32
    public let processName: String
    public let childCount: Int
    /// The Discord root plus every descendant process in its tree.
    public let pids: [Int32]

    public init(rootPid: Int32, processName: String, childCount: Int, pids: [Int32]) {
        self.rootPid = rootPid
        self.processName = processName
        self.childCount = childCount
        self.pids = pids
    }
}

public protocol ProcessListProviding {
    func listProcesses() -> [ProcessEntry]
}

public enum ProcessListParser {
    /// Parses `ps -axo pid=,ppid=,comm=` output.
    public static func parse(_ output: String) -> [ProcessEntry] {
        var entries: [ProcessEntry] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count == 3, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            entries.append(ProcessEntry(pid: pid, ppid: ppid, command: String(parts[2])))
        }
        return entries
    }
}

public struct PSProcessListProvider: ProcessListProviding {
    public init() {}

    public func listProcesses() -> [ProcessEntry] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,comm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return [] }
            let output = String(data: data, encoding: .utf8) ?? ""
            return ProcessListParser.parse(output)
        } catch {
            return []
        }
    }
}

public final class DiscordProcessFinder {
    private let provider: ProcessListProviding

    public init(provider: ProcessListProviding = PSProcessListProvider()) {
        self.provider = provider
    }

    public func findDiscordRoot() -> DiscordProcessInfo? {
        Self.findDiscordRoot(in: provider.listProcesses())
    }

    public static func isDiscordProcess(_ entry: ProcessEntry) -> Bool {
        let lower = entry.command.lowercased()
        let base = URL(fileURLWithPath: entry.command).lastPathComponent.lowercased()
        let roots = ["discord", "discord ptb", "discord canary", "discord development"]
        if roots.contains(base) { return true }
        for root in roots where base.hasPrefix(root + " helper") {
            return true
        }
        let appMarkers = [
            "/discord.app/contents/",
            "/discord ptb.app/contents/",
            "/discord canary.app/contents/",
            "/discord development.app/contents/"
        ]
        return appMarkers.contains { lower.contains($0) }
    }

    public static func findDiscordRoot(in entries: [ProcessEntry]) -> DiscordProcessInfo? {
        let matches = entries.filter(isDiscordProcess)
        guard !matches.isEmpty else { return nil }
        let matchedPids = Set(matches.map(\.pid))
        var roots = matches.filter { !matchedPids.contains($0.ppid) }
        if roots.isEmpty { roots = matches }

        var best: DiscordProcessInfo?
        for root in roots.sorted(by: { $0.pid < $1.pid }) {
            var visited: Set<Int32> = [root.pid]
            var queue: [Int32] = [root.pid]
            var head = 0
            while head < queue.count {
                let current = queue[head]
                head += 1
                for process in matches where process.ppid == current && !visited.contains(process.pid) {
                    visited.insert(process.pid)
                    queue.append(process.pid)
                }
            }
            let pids = visited.sorted()
            let info = DiscordProcessInfo(
                rootPid: root.pid,
                processName: URL(fileURLWithPath: root.command).lastPathComponent,
                childCount: max(0, pids.count - 1),
                pids: pids
            )
            if let currentBest = best {
                if info.childCount > currentBest.childCount ||
                    (info.childCount == currentBest.childCount && info.rootPid < currentBest.rootPid) {
                    best = info
                }
            } else {
                best = info
            }
        }
        return best
    }
}
