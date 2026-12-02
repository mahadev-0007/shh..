import Foundation

/// One saved chat: enough to find it again and resume it.
public struct ChatRecord: Codable, Equatable, Identifiable {
    public var id: String
    /// The server's slug in servers.conf.
    public var server: String
    public var projectDir: String
    /// Claude Code's session id, once the first turn has reported it.
    public var sessionID: String?
    public var title: String
    public var lastUsed: Double
    /// How many lines of the remote out.jsonl have been read (durable chats).
    public var remoteLines: Int?
    /// True when this chat runs inside tmux on the server.
    public var durable: Bool?

    public init(id: String = UUID().uuidString, server: String, projectDir: String,
                sessionID: String? = nil, title: String = "New chat",
                lastUsed: Double = Date().timeIntervalSince1970) {
        self.id = id; self.server = server; self.projectDir = projectDir
        self.sessionID = sessionID; self.title = title; self.lastUsed = lastUsed
    }
}

/// Settings kept per server and folder.
public struct WorkspaceSettings: Codable, Equatable {
    public var preset: PermissionPreset = .acceptEdits
    /// `!` commands, oldest first.
    public var shellHistory: [String] = []
    /// The model to ask for (`opus`, `sonnet`, …); nil is Claude Code's default.
    public var model: String?
    public init() {}
}

/// Owns chats.json. It is a separate file from sshm.json on purpose: that one
/// is shared with the Ubuntu app and the terminal UI, and nothing about chats
/// should be able to damage it.
public final class ChatStore {
    private struct File: Codable {
        var version = 1
        var chats: [ChatRecord] = []
        var workspaces: [String: WorkspaceSettings] = [:]
    }

    public let directory: URL
    private var file = File()
    private var url: URL { directory.appendingPathComponent("chats.json") }
    public var onChange: (() -> Void)?

    public init(directory: URL) {
        self.directory = directory
        if let data = try? Data(contentsOf: url),
           let f = try? JSONDecoder().decode(File.self, from: data) {
            file = f
        }
    }

    /// Newest first.
    public var chats: [ChatRecord] { file.chats.sorted { $0.lastUsed > $1.lastUsed } }

    public func chat(id: String) -> ChatRecord? { file.chats.first { $0.id == id } }

    public func chats(server: String, projectDir: String) -> [ChatRecord] {
        chats.filter { $0.server == server && $0.projectDir == projectDir }
    }

    public func chat(server: String, sessionID: String) -> ChatRecord? {
        file.chats.first { $0.server == server && $0.sessionID == sessionID }
    }

    public func save(_ record: ChatRecord) {
        if let i = file.chats.firstIndex(where: { $0.id == record.id }) {
            guard file.chats[i] != record else { return }
            file.chats[i] = record
        } else {
            file.chats.append(record)
        }
        write()
    }

    public func update(id: String, _ body: (inout ChatRecord) -> Void) {
        guard var r = chat(id: id) else { return }
        body(&r)
        save(r)
    }

    public func delete(id: String) {
        file.chats.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: logURL(chatID: id))
        write()
    }

    // MARK: - workspaces

    private func key(_ server: String, _ dir: String) -> String { "\(server)|\(dir)" }

    public func workspace(server: String, projectDir: String) -> WorkspaceSettings {
        file.workspaces[key(server, projectDir)] ?? WorkspaceSettings()
    }

    public func updateWorkspace(server: String, projectDir: String,
                                _ body: (inout WorkspaceSettings) -> Void) {
        var w = workspace(server: server, projectDir: projectDir)
        body(&w)
        file.workspaces[key(server, projectDir)] = w
        write()
    }

    // MARK: - files

    /// The raw-line log for a chat. Also what a reopened chat is rebuilt from.
    public func logURL(chatID: String) -> URL {
        directory.appendingPathComponent("chats").appendingPathComponent("\(chatID).log")
    }

    private func write() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(file) else { return }
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        onChange?()
    }
}

/// A chat title from its first message: one line, not too long.
public func chatTitle(from message: String) -> String {
    let line = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return "New chat" }
    return trimmed.count > 60 ? String(trimmed.prefix(60)) + "…" : trimmed
}

/// Every raw line that crosses the Claude channel, in order, on disk.
///
/// Each line is prefixed with its direction:
///   `> ` sent to Claude's stdin    `< ` read from its stdout
///   `! ` stderr or a local note    `$ ` a finished shell command (JSON)
public final class ChatLog {
    public enum Direction: String { case sent = ">", received = "<", note = "!", shell = "$" }

    public let url: URL
    private var handle: FileHandle?

    public init(url: URL) {
        self.url = url
    }

    public func append(_ direction: Direction, _ line: String) {
        if handle == nil {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
        }
        handle?.write(Data("\(direction.rawValue) \(line)\n".utf8))
    }

    /// Read the log back as (direction, line) pairs.
    public func entries() -> [(Direction, String)] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { raw in
                guard raw.count >= 2, let d = Direction(rawValue: String(raw.prefix(1)))
                else { return nil }
                return (d, String(raw.dropFirst(2)))
            }
    }

    /// Rebuild a transcript from the log. Stream deltas are skipped: every
    /// block they build also arrives whole in an `assistant` line.
    /// - Parameter endTurn: false keeps a turn the log left unfinished open,
    ///   for a chat whose Claude Code may still be running on the server.
    public func replay(endTurn: Bool = true) -> Transcript {
        var t = Transcript()
        for (direction, line) in entries() {
            switch direction {
            case .sent:
                if let text = ClaudeCommand.text(ofUserLine: line) { t.addUser(text) }
                else if let a = ClaudeCommand.promptAnswer(ofLine: line) {
                    t.resolvePrompt(id: a.requestID, status: a.status, answer: a.answer)
                }
            case .received:
                if line.hasPrefix("{\"type\":\"stream_event\"") { continue }
                if let e = try? StreamEvent.parse(line) { _ = t.apply(e) }
            case .shell:
                if let card = ShellCardCodec.decode(line) { t.addShell(card) }
            case .note:
                break
            }
        }
        if endTurn { _ = t.endTurn() }
        return t
    }
}

/// Shell cards go in the log as one JSON line each, once they finish.
public enum ShellCardCodec {
    public static func encode(_ c: ShellCard) -> String {
        let o: [String: Any] = [
            "id": c.id, "command": c.command, "output": c.output,
            "exit": c.exitCode.map { Int($0) } ?? -1,
            "started": c.startedAt.timeIntervalSince1970,
            "duration": c.duration ?? 0, "stopped": c.stopped,
        ]
        let d = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    public static func decode(_ line: String) -> ShellCard? {
        guard let d = line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let id = o["id"] as? String, let command = o["command"] as? String
        else { return nil }
        let exit = o["exit"] as? Int ?? -1
        let stopped = o["stopped"] as? Bool ?? false
        return ShellCard(id: id, command: command, output: o["output"] as? String ?? "",
                         // a card in the log is over, whatever it says
                         exitCode: Int32(exit < 0 && !stopped ? 255 : exit),
                         startedAt: Date(timeIntervalSince1970: o["started"] as? Double ?? 0),
                         duration: o["duration"] as? Double, stopped: stopped)
    }
}
