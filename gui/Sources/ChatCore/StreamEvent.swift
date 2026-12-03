import Foundation

/// Splits a byte stream into lines.
///
/// One SSH data chunk can hold half a line or several, and a chunk boundary can
/// fall in the middle of a multi-byte character, so the split happens on bytes
/// and decoding waits until a line is whole.
public struct LineBuffer {
    private var pending = Data()

    public init() {}

    /// Feed a chunk; get back every line it completed, without the newline.
    public mutating func append(_ chunk: Data) -> [String] {
        pending.append(chunk)
        var lines: [String] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            var line = pending[pending.startIndex..<nl]
            if line.last == 0x0D { line = line.dropLast() }
            lines.append(String(decoding: line, as: UTF8.self))
            pending = Data(pending[pending.index(after: nl)...])
        }
        return lines
    }

    /// Whatever is left when the stream ends without a final newline.
    public mutating func flush() -> String? {
        guard !pending.isEmpty else { return nil }
        defer { pending = Data() }
        return String(decoding: pending, as: UTF8.self)
    }
}

/// One content block of an assistant message.
public enum AssistantBlock: Equatable {
    case text(String)
    case toolUse(id: String, name: String, input: JSONValue)
    case thinking
}

public struct ToolResult: Equatable {
    public var toolUseID: String
    public var text: String
    public var isError: Bool
}

public struct TurnResult: Equatable {
    public var subtype: String
    public var isError: Bool
    public var text: String
    public var sessionID: String?
    public var costUSD: Double?
    public var durationMS: Double?
    /// Tool calls the permission settings refused, by tool_use_id.
    public var deniedToolUseIDs: [String]
    public var deniedToolNames: [String]
}

/// One line of Claude Code's `--output-format stream-json`, reduced to what the
/// chat needs. The field names come from real output of Claude Code 2.1; a line
/// that doesn't fit is `.other`, never an error, because new event types show
/// up between releases.
public enum StreamEvent: Equatable {
    case sessionInit(sessionID: String, model: String?, cwd: String?, tools: [String])
    /// A new assistant message is starting to stream.
    case messageStart(messageID: String)
    case textBlockStart(index: Int)
    case textDelta(index: Int, text: String)
    case thinkingStart
    case toolBlockStart(index: Int, id: String, name: String)
    /// A complete content block (Claude Code emits one `assistant` line per
    /// block, all sharing the message id).
    case assistant(messageID: String, blocks: [AssistantBlock])
    case toolResults([ToolResult])
    case result(TurnResult)
    case controlResponse(requestID: String, ok: Bool)
    /// Claude Code is waiting for the user: may it use this tool, or (for
    /// AskUserQuestion) what are the answers.
    case promptRequest(PromptRequest)
    /// It stopped waiting for that answer.
    case promptCancelled(requestID: String)
    /// A request of a kind this client doesn't serve; it still needs a reply.
    case unsupportedRequest(requestID: String, subtype: String)
    /// Claude Code's own marker that the turn was interrupted.
    case interrupted
    /// The rest of a subagent's inner conversation (its streaming); not shown.
    case nested
    /// Something a subagent said or a tool it started. `parent` is the id of
    /// the Agent tool call that spawned it.
    case agentBlocks(parent: String, blocks: [AssistantBlock])
    /// Results of tools a subagent ran.
    case agentResults(parent: String, results: [ToolResult])
    /// A running count for a subagent, sent every so often.
    case agentProgress(AgentProgress)
    /// A subagent finished (or failed, or was stopped).
    case agentFinished(taskID: String, toolUseID: String, status: String, summary: String,
                       progress: AgentProgress?)
    /// An agent or a shell command started as a task of its own.
    case taskStarted(TaskInfo)
    /// A task changed: it ended (`completed`, `failed`, `killed`) or moved to
    /// the background.
    case taskUpdated(id: String, status: String?, background: Bool?)
    /// Every task running in the background right now.
    case backgroundTasks([TaskInfo])
    /// `/clear`: Claude Code dropped the conversation and started a new one.
    case conversationReset
    /// `/compact` (or an automatic one): the conversation was summarised.
    case compacted(before: Int?, after: Int?)
    case other(type: String, subtype: String?)

    public enum ParseError: Error { case notJSON, notAnObject, noType }

    public static func parse(_ line: String) throws -> StreamEvent {
        guard let data = line.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data) else {
            throw ParseError.notJSON
        }
        guard let o = any as? [String: Any] else { throw ParseError.notAnObject }
        return try parse(object: o)
    }

    private static func parse(object o: [String: Any]) throws -> StreamEvent {
        guard let type = o["type"] as? String else { throw ParseError.noType }
        let subtype = o["subtype"] as? String

        // parent_tool_use_id is set on everything a subagent says and does
        if type != "result", let parent = o["parent_tool_use_id"] as? String, !parent.isEmpty {
            switch type {
            case "assistant":
                if case .assistant(_, let blocks) = try parse(stripping: o), !blocks.isEmpty {
                    return .agentBlocks(parent: parent, blocks: blocks)
                }
            case "user":
                if case .toolResults(let r) = try parse(stripping: o) {
                    return .agentResults(parent: parent, results: r)
                }
            default:
                break
            }
            return .nested
        }

        switch type {
        case "system":
            switch subtype {
            case "task_progress":
                if let p = AgentProgress(o) { return .agentProgress(p) }
            case "task_notification":
                if let task = o["task_id"] as? String {
                    return .agentFinished(taskID: task,
                                          toolUseID: o["tool_use_id"] as? String ?? "",
                                          status: o["status"] as? String ?? "",
                                          summary: o["summary"] as? String ?? "",
                                          progress: AgentProgress(o))
                }
            case "task_started":
                if let t = TaskInfo(o) { return .taskStarted(t) }
            case "task_updated":
                if let id = o["task_id"] as? String {
                    let patch = o["patch"] as? [String: Any] ?? [:]
                    return .taskUpdated(id: id, status: patch["status"] as? String,
                                        background: patch["is_backgrounded"] as? Bool)
                }
            case "compact_boundary":
                let m = o["compact_metadata"] as? [String: Any] ?? [:]
                return .compacted(before: m["pre_tokens"] as? Int, after: m["post_tokens"] as? Int)
            case "background_tasks_changed":
                let list = o["tasks"] as? [[String: Any]] ?? []
                return .backgroundTasks(list.compactMap { t in
                    var t = t
                    t["is_backgrounded"] = true
                    return TaskInfo(t)
                })
            default:
                break
            }
            guard subtype == "init", let sid = o["session_id"] as? String else {
                return .other(type: type, subtype: subtype)
            }
            return .sessionInit(sessionID: sid, model: o["model"] as? String,
                                cwd: o["cwd"] as? String,
                                tools: (o["tools"] as? [String]) ?? [])

        case "stream_event":
            guard let e = o["event"] as? [String: Any],
                  let et = e["type"] as? String else { return .other(type: type, subtype: nil) }
            let index = e["index"] as? Int ?? 0
            switch et {
            case "message_start":
                let id = (e["message"] as? [String: Any])?["id"] as? String ?? ""
                return .messageStart(messageID: id)
            case "content_block_start":
                let b = e["content_block"] as? [String: Any] ?? [:]
                switch b["type"] as? String {
                case "text": return .textBlockStart(index: index)
                case "thinking", "redacted_thinking": return .thinkingStart
                case "tool_use", "server_tool_use":
                    return .toolBlockStart(index: index, id: b["id"] as? String ?? "",
                                           name: b["name"] as? String ?? "tool")
                default: return .other(type: type, subtype: et)
                }
            case "content_block_delta":
                let d = e["delta"] as? [String: Any] ?? [:]
                if d["type"] as? String == "text_delta", let t = d["text"] as? String {
                    return .textDelta(index: index, text: t)
                }
                return .other(type: type, subtype: et)
            default:
                return .other(type: type, subtype: et)
            }

        case "assistant":
            guard let m = o["message"] as? [String: Any] else {
                return .other(type: type, subtype: nil)
            }
            let content = m["content"] as? [[String: Any]] ?? []
            let blocks: [AssistantBlock] = content.compactMap { b in
                switch b["type"] as? String {
                case "text":
                    return .text(b["text"] as? String ?? "")
                case "tool_use", "server_tool_use":
                    return .toolUse(id: b["id"] as? String ?? "",
                                    name: b["name"] as? String ?? "tool",
                                    input: JSONValue(any: b["input"] ?? [:]))
                case "thinking", "redacted_thinking":
                    return .thinking
                default:
                    return nil
                }
            }
            return .assistant(messageID: m["id"] as? String ?? "", blocks: blocks)

        case "user":
            // tool results fed back to Claude; plain user text is our own echo
            let content = (o["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            let results: [ToolResult] = content.compactMap { b in
                guard b["type"] as? String == "tool_result",
                      let id = b["tool_use_id"] as? String else { return nil }
                return ToolResult(toolUseID: id, text: flatten(b["content"]),
                                  isError: b["is_error"] as? Bool ?? false)
            }
            if results.isEmpty {
                let text = content.compactMap { $0["text"] as? String }.joined()
                if text.hasPrefix("[Request interrupted by user") { return .interrupted }
                return .other(type: type, subtype: nil)
            }
            return .toolResults(results)

        case "result":
            let denials = o["permission_denials"] as? [[String: Any]] ?? []
            return .result(TurnResult(
                subtype: subtype ?? "",
                isError: o["is_error"] as? Bool ?? (subtype != "success"),
                text: o["result"] as? String ?? "",
                sessionID: o["session_id"] as? String,
                costUSD: o["total_cost_usd"] as? Double,
                durationMS: o["duration_ms"] as? Double,
                deniedToolUseIDs: denials.compactMap { $0["tool_use_id"] as? String },
                deniedToolNames: denials.compactMap { $0["tool_name"] as? String }))

        case "control_request":
            let r = o["request"] as? [String: Any] ?? [:]
            guard r["subtype"] as? String == "can_use_tool",
                  let id = o["request_id"] as? String,
                  let tool = r["tool_name"] as? String else {
                if let id = o["request_id"] as? String {
                    return .unsupportedRequest(requestID: id,
                                               subtype: r["subtype"] as? String ?? "")
                }
                return .other(type: type, subtype: r["subtype"] as? String)
            }
            // "always allow" is only offered when Claude Code proposes a rule
            let rule = (r["permission_suggestions"] as? [[String: Any]])?
                .first { $0["type"] as? String == "addRules" }
            return .promptRequest(PromptRequest(
                requestID: id, toolName: tool, toolUseID: r["tool_use_id"] as? String,
                input: JSONValue(any: r["input"] ?? [String: Any]()),
                rule: rule.map(JSONValue.init(any:))))

        case "conversation_reset":
            return .conversationReset

        case "control_cancel_request":
            return .promptCancelled(requestID: o["request_id"] as? String ?? "")

        case "control_response":
            let r = o["response"] as? [String: Any] ?? [:]
            return .controlResponse(requestID: r["request_id"] as? String ?? "",
                                    ok: r["subtype"] as? String == "success")

        default:
            return .other(type: type, subtype: subtype)
        }
    }

    /// The same line as if the main agent had said it.
    private static func parse(stripping o: [String: Any]) throws -> StreamEvent {
        var copy = o
        copy["parent_tool_use_id"] = nil
        return try parse(object: copy)
    }

    /// A tool result's content is a string, or a list of blocks of which the
    /// text ones matter.
    private static func flatten(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let list = content as? [[String: Any]] {
            return list.compactMap { b -> String? in
                switch b["type"] as? String {
                case "text": return b["text"] as? String
                case "image": return "[image]"
                default: return nil
                }
            }.joined(separator: "\n")
        }
        return ""
    }
}

/// Counters for a subagent, from `task_progress` and `task_notification`.
public struct AgentProgress: Equatable {
    public var taskID: String
    public var toolUseID: String
    public var toolUses: Int
    public var tokens: Int
    public var durationMS: Int
    public var lastTool: String?

    init?(_ o: [String: Any]) {
        let id = o["tool_use_id"] as? String ?? ""
        taskID = o["task_id"] as? String ?? ""
        guard !id.isEmpty || !taskID.isEmpty else { return nil }
        let usage = o["usage"] as? [String: Any] ?? [:]
        toolUseID = id
        toolUses = usage["tool_uses"] as? Int ?? 0
        tokens = usage["total_tokens"] as? Int ?? 0
        durationMS = usage["duration_ms"] as? Int ?? 0
        lastTool = o["last_tool_name"] as? String
    }
}

/// A task as Claude Code announces it: a subagent or a shell command.
public struct TaskInfo: Equatable {
    public var id: String
    public var toolUseID: String
    public var isAgent: Bool
    public var title: String
    public var type: String
    public var background: Bool
    /// The task of the agent that started this one, if an agent did.
    public var parent: String?

    init?(_ o: [String: Any]) {
        guard let id = o["task_id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        toolUseID = o["tool_use_id"] as? String ?? ""
        isAgent = (o["task_type"] as? String ?? "").contains("agent")
        title = o["description"] as? String ?? ""
        type = o["subagent_type"] as? String ?? ""
        background = o["is_backgrounded"] as? Bool ?? false
        parent = o["parent_task_id"] as? String
    }
}

/// A question from Claude Code that only the user can answer.
public struct PromptRequest: Equatable {
    public var requestID: String
    public var toolName: String
    public var toolUseID: String?
    public var input: JSONValue
    /// The permission rule Claude Code suggests for "always allow".
    public var rule: JSONValue?
}

/// A JSON value kept in a form that is Equatable and can be printed back.
public indirect enum JSONValue: Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([(key: String, value: JSONValue)])

    public static func == (a: JSONValue, b: JSONValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.number(let x), .number(let y)): return x == y
        case (.string(let x), .string(let y)): return x == y
        case (.array(let x), .array(let y)): return x == y
        case (.object(let x), .object(let y)):
            return x.count == y.count
                && zip(x, y).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        default: return false
        }
    }

    public init(any: Any) {
        switch any {
        case let s as String: self = .string(s)
        case let n as NSNumber:
            // JSONSerialization hands booleans back as NSNumber too
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) }
            else { self = .number(n.doubleValue) }
        case let a as [Any]: self = .array(a.map(JSONValue.init(any:)))
        case let d as [String: Any]:
            self = .object(d.keys.sorted().map { (key: $0, value: JSONValue(any: d[$0]!)) })
        default: self = .null
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let pairs) = self { return pairs.first { $0.key == key }?.value }
        return nil
    }

    /// Back to what JSONSerialization takes.
    public var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let a): return a.map(\.any)
        case .object(let pairs):
            return Dictionary(pairs.map { ($0.key, $0.value.any) }, uniquingKeysWith: { a, _ in a })
        }
    }

    public var arrayValue: [JSONValue] {
        if case .array(let a) = self { return a }
        return []
    }

    public var boolValue: Bool {
        if case .bool(let b) = self { return b }
        return false
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// Indented text for the expanded view of a tool card.
    public func pretty(indent: Int = 0) -> String {
        let pad = String(repeating: "  ", count: indent)
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n):
            return n == n.rounded() && abs(n) < 1e15 ? String(Int64(n)) : String(n)
        case .string(let s): return s
        case .array(let a):
            if a.isEmpty { return "[]" }
            return a.map { "\(pad)- " + $0.pretty(indent: indent + 1) }.joined(separator: "\n")
        case .object(let pairs):
            if pairs.isEmpty { return "{}" }
            return pairs.map { p in
                let v = p.value.pretty(indent: indent + 1)
                // nested values and multi-line strings start on their own line
                return v.contains("\n") ? "\(pad)\(p.key):\n\(v)" : "\(pad)\(p.key): \(v)"
            }.joined(separator: "\n")
        }
    }
}
