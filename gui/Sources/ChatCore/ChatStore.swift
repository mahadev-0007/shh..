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

    /// What of a received line is worth keeping, or nil for nothing.
    ///
    /// The log is what a reopened chat is rebuilt from, and it is read whole,
    /// so it holds only what the conversation shows. Stream deltas are left
    /// out (every block they build also arrives whole), and so is the output
    /// of the tools a subagent ran, of which only "it worked" is ever shown.
    /// A long session with agents taking screenshots is otherwise 100 MB.
    public static func slim(_ line: String) -> String? {
        if line.hasPrefix("{\"type\":\"stream_event\"") { return nil }
        guard line.utf8.count > 4096, line.hasPrefix("{\"type\":\"user\""),
              let data = line.data(using: .utf8),
              var o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var message = o["message"] as? [String: Any],
              var content = message["content"] as? [[String: Any]] else { return line }
        let nested = !((o["parent_tool_use_id"] as? String) ?? "").isEmpty
        for i in content.indices where content[i]["type"] as? String == "tool_result" {
            if nested {
                content[i]["content"] = ""
            } else if let blocks = content[i]["content"] as? [[String: Any]] {
                // pictures are shown as the word "[image]" anyway
                content[i]["content"] = blocks.map { b -> [String: Any] in
                    b["type"] as? String == "image" ? ["type": "text", "text": "[image]"] : b
                }
            }
        }
        message["content"] = content
        o["message"] = message
        // a second copy of the same output
        o["tool_use_result"] = nil
        o["tool_result_meta"] = nil
        guard let out = try? JSONSerialization.data(withJSONObject: o) else { return line }
        return String(decoding: out, as: UTF8.self)
    }

    /// Read the log back as (direction, line) pairs. Lines `slim` would have
    /// dropped are skipped before they cost anything.
    public func entries() -> [(Direction, String)] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [] }
        let skip = Array("< {\"type\":\"stream_event\"".utf8)
        var out: [(Direction, String)] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            let end = bytes.count
            while start < end {
                var nl = start
                if let p = memchr(bytes.baseAddress! + start, 0x0A, end - start) {
                    nl = bytes.baseAddress!.distance(to: p.assumingMemoryBound(to: UInt8.self))
                } else {
                    nl = end
                }
                let n = nl - start
                defer { start = nl + 1 }
                guard n >= 2, bytes[start + 1] == 0x20,
                      let d = Direction(rawValue: String(UnicodeScalar(bytes[start]))) else { continue }
                if n >= skip.count, memcmp(bytes.baseAddress! + start, skip, skip.count) == 0 { continue }
                let body = UnsafeBufferPointer(rebasing: bytes[(start + 2)..<nl])
                out.append((d, String(decoding: body, as: UTF8.self)))
            }
        }
        return out
    }

    /// Rewrite a log written before lines were slimmed. Returns true if the
    /// file got smaller.
    @discardableResult
    public func compact() -> Bool {
        guard handle == nil,
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size > 2_000_000 else { return false }
        var out = Data()
        out.reserveCapacity(size / 4)
        for (d, line) in entries() {
            let kept = d == .received ? Self.slim(line) : line
            guard let kept else { continue }
            out.append(Data("\(d.rawValue) \(kept)\n".utf8))
        }
        guard out.count < size * 9 / 10 else { return false }
        return (try? out.write(to: url, options: .atomic)) != nil
    }

    /// Rebuild a transcript from the log. Stream deltas are skipped: every
    /// block they build also arrives whole in an `assistant` line.
    /// - Parameter endTurn: false keeps a turn the log left unfinished open,
    ///   for a chat whose Claude Code may still be running on the server.
    public func replay(endTurn: Bool = true) -> Transcript {
        compact()
        var t = Transcript()
        for (direction, line) in entries() {
            switch direction {
            case .sent:
                if let text = ClaudeCommand.text(ofUserLine: line) { t.addUser(text) }
                else if let a = ClaudeCommand.promptAnswer(ofLine: line) {
                    t.resolvePrompt(id: a.requestID, status: a.status, answer: a.answer)
                }
            case .received:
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
