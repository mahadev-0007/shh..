import Foundation

/// A tool call Claude made, and what came back.
public struct ToolCard: Equatable {
    public enum Status: Equatable { case running, done, failed, denied }
    public var id: String
    public var name: String
    /// The one thing worth showing collapsed: the file, the command, the pattern.
    public var summary: String
    public var input: JSONValue
    public var result: String?
    public var status: Status
}

/// A `!` command run from the input bar.
public struct ShellCard: Equatable {
    public var id: String
    public var command: String
    public var output: String
    /// nil while it is still running.
    public var exitCode: Int32?
    public var startedAt: Date
    public var duration: TimeInterval?
    public var stopped: Bool

    public var isRunning: Bool { exitCode == nil && !stopped }

    public init(id: String, command: String, output: String, exitCode: Int32?,
                startedAt: Date, duration: TimeInterval?, stopped: Bool) {
        self.id = id; self.command = command; self.output = output
        self.exitCode = exitCode; self.startedAt = startedAt
        self.duration = duration; self.stopped = stopped
    }
}

/// One of the questions in an AskUserQuestion request.
public struct PromptQuestion: Equatable {
    public var question: String
    public var header: String
    public var options: [(label: String, detail: String)]
    public var multiSelect: Bool

    public static func == (a: PromptQuestion, b: PromptQuestion) -> Bool {
        a.question == b.question && a.header == b.header && a.multiSelect == b.multiSelect
            && a.options.map(\.label) == b.options.map(\.label)
    }
}

/// Claude Code waiting on the user: a permission to grant, or questions to
/// answer.
public struct PromptCard: Equatable {
    public enum Status: Equatable { case pending, allowed, denied, answered, expired }

    public var id: String
    public var toolName: String
    public var toolUseID: String?
    public var input: JSONValue
    public var rule: JSONValue?
    public var status: Status = .pending
    /// What was answered, for the line left behind.
    public var answer = ""

    public var isQuestion: Bool { toolName == "AskUserQuestion" }
    public var summary: String { ToolSummary.make(name: toolName, input: input) }

    public var questions: [PromptQuestion] {
        (input["questions"]?.arrayValue ?? []).compactMap { q in
            guard let text = q["question"]?.stringValue else { return nil }
            return PromptQuestion(
                question: text, header: q["header"]?.stringValue ?? "",
                options: (q["options"]?.arrayValue ?? []).compactMap { o in
                    o["label"]?.stringValue.map { ($0, o["description"]?.stringValue ?? "") }
                },
                multiSelect: q["multiSelect"]?.boolValue ?? false)
        }
    }
}

public enum ChatItem: Equatable {
    case prompt(PromptCard)
    case user(id: String, text: String)
    case assistant(id: String, text: String, streaming: Bool)
    case tool(ToolCard)
    case shell(ShellCard)
    case notice(id: String, text: String, isError: Bool)

    public var id: String {
        switch self {
        case .user(let id, _), .assistant(let id, _, _), .notice(let id, _, _): return id
        case .tool(let c): return c.id
        case .shell(let c): return c.id
        case .prompt(let c): return c.id
        }
    }
}

/// The message list, built by feeding it stream events.
///
/// It is deliberately a pure reducer: no I/O, no timers, no UI types. Replaying
/// a saved log through it rebuilds the same list, which is how a chat comes
/// back after the app restarts.
public struct Transcript {
    public enum Change: Equatable {
        case appended(Int)
        case updated(Int)
    }

    public private(set) var items: [ChatItem] = []
    /// The session id from the latest init or result.
    public private(set) var sessionID: String?
    public private(set) var model: String?
    /// True between a message going out and its result coming back.
    public private(set) var turnActive = false
    /// Tools refused by the permission settings in the last turn.
    public private(set) var lastDeniedTools: [String] = []

    private var currentMessageID = ""
    private var interrupted = false
    /// Streaming text items by "<message id>:<block index>".
    private var streaming: [String: Int] = [:]
    private var counter = 0

    public init() {}

    private mutating func nextID(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)-\(counter)"
    }

    private mutating func append(_ item: ChatItem) -> Change {
        items.append(item)
        return .appended(items.count - 1)
    }

    // MARK: - local additions

    @discardableResult
    public mutating func addUser(_ text: String) -> Change {
        turnActive = true
        interrupted = false
        lastDeniedTools = []
        return append(.user(id: nextID("u"), text: text))
    }

    @discardableResult
    public mutating func addNotice(_ text: String, isError: Bool = false) -> Change {
        append(.notice(id: nextID("n"), text: text, isError: isError))
    }

    @discardableResult
    public mutating func addShell(_ card: ShellCard) -> Change {
        append(.shell(card))
    }

    /// Change a shell card in place. Returns nil when the id isn't in the list.
    public mutating func updateShell(id: String, _ body: (inout ShellCard) -> Void) -> Change? {
        guard let i = items.lastIndex(where: { $0.id == id }),
              case .shell(var card) = items[i] else { return nil }
        body(&card)
        items[i] = .shell(card)
        return .updated(i)
    }

    /// The turn is over without a result line: the process died or was stopped.
    public mutating func endTurn() -> [Change] {
        turnActive = false
        return finishStreaming() + failRunningTools(as: .failed) + expirePrompts()
    }

    /// The request Claude Code is waiting on, if any.
    public var pendingPrompt: PromptCard? {
        for item in items.reversed() {
            if case .prompt(let c) = item, c.status == .pending { return c }
        }
        return nil
    }

    public func prompt(id: String) -> PromptCard? {
        for item in items { if case .prompt(let c) = item, c.id == id { return c } }
        return nil
    }

    /// Record how a prompt was answered.
    @discardableResult
    public mutating func resolvePrompt(id: String, status: PromptCard.Status,
                                       answer: String = "") -> Change? {
        guard let i = items.lastIndex(where: { $0.id == id }),
              case .prompt(var card) = items[i], card.status == .pending else { return nil }
        card.status = status
        card.answer = answer
        items[i] = .prompt(card)
        return .updated(i)
    }

    /// Nothing is waiting for an answer once the turn is over.
    private mutating func expirePrompts() -> [Change] {
        var changes: [Change] = []
        for i in items.indices {
            guard case .prompt(var card) = items[i], card.status == .pending else { continue }
            card.status = .expired
            items[i] = .prompt(card)
            changes.append(.updated(i))
        }
        return changes
    }

    // MARK: - stream events

    public mutating func apply(_ event: StreamEvent) -> [Change] {
        switch event {
        case .sessionInit(let sid, let m, _, _):
            sessionID = sid
            model = m ?? model
            return []

        case .messageStart(let id):
            currentMessageID = id
            return []

        case .textBlockStart(let index):
            let key = "\(currentMessageID):\(index)"
            guard streaming[key] == nil else { return [] }
            let change = append(.assistant(id: nextID("a"), text: "", streaming: true))
            streaming[key] = items.count - 1
            return [change]

        case .textDelta(let index, let text):
            let key = "\(currentMessageID):\(index)"
            if streaming[key] == nil {
                // a delta with no block start: make the bubble now
                _ = append(.assistant(id: nextID("a"), text: "", streaming: true))
                streaming[key] = items.count - 1
            }
            guard let i = streaming[key],
                  case .assistant(let id, let old, _) = items[i] else { return [] }
            items[i] = .assistant(id: id, text: old + text, streaming: true)
            return [.updated(i)]

        case .assistant(let messageID, let blocks):
            var changes: [Change] = []
            for block in blocks {
                switch block {
                case .text(let full):
                    // the streamed copy of this block, if partial messages are on
                    let mine = streaming
                        .filter { $0.key.hasPrefix("\(messageID):") }
                        .min { $0.value < $1.value }
                    if let (key, i) = mine, case .assistant(let id, _, _) = items[i] {
                        items[i] = .assistant(id: id, text: full, streaming: false)
                        streaming[key] = nil
                        changes.append(.updated(i))
                    } else if !full.isEmpty {
                        changes.append(append(.assistant(id: nextID("a"), text: full,
                                                         streaming: false)))
                    }
                case .toolUse(let id, let name, let input):
                    guard !items.contains(where: { $0.id == id }) else { continue }
                    changes.append(append(.tool(ToolCard(
                        id: id, name: name,
                        summary: ToolSummary.make(name: name, input: input),
                        input: input, result: nil, status: .running))))
                case .thinking:
                    break
                }
            }
            return changes

        case .promptRequest(let r):
            guard prompt(id: r.requestID) == nil else { return [] }
            return [append(.prompt(PromptCard(id: r.requestID, toolName: r.toolName,
                                              toolUseID: r.toolUseID, input: r.input,
                                              rule: r.rule)))]

        case .unsupportedRequest:
            return []

        case .promptCancelled(let id):
            return resolvePrompt(id: id, status: .expired).map { [$0] } ?? []

        case .toolResults(let results):
            var changes: [Change] = []
            for r in results {
                // the tool ran or was refused, so its prompt was answered,
                // here or somewhere else
                for i in items.indices {
                    guard case .prompt(var card) = items[i], card.status == .pending,
                          card.toolUseID == r.toolUseID else { continue }
                    card.status = card.isQuestion ? .answered : (r.isError ? .denied : .allowed)
                    items[i] = .prompt(card)
                    changes.append(.updated(i))
                }
                guard let i = items.lastIndex(where: { $0.id == r.toolUseID }),
                      case .tool(var card) = items[i] else { continue }
                card.result = r.text
                card.status = r.isError ? .failed : .done
                items[i] = .tool(card)
                changes.append(.updated(i))
            }
            return changes

        case .result(let r):
            turnActive = false
            if let sid = r.sessionID { sessionID = sid }
            var changes = finishStreaming() + expirePrompts()
            for id in r.deniedToolUseIDs {
                guard let i = items.lastIndex(where: { $0.id == id }),
                      case .tool(var card) = items[i] else { continue }
                card.status = .denied
                items[i] = .tool(card)
                changes.append(.updated(i))
            }
            lastDeniedTools = r.deniedToolNames
            changes += failRunningTools(as: .failed)
            if interrupted {
                // the error result that follows an interrupt is not a failure
                interrupted = false
                changes.append(addNotice("Stopped."))
            } else if r.isError {
                let text = r.text.isEmpty ? Self.describe(subtype: r.subtype) : r.text
                changes.append(addNotice(text, isError: true))
            }
            return changes

        case .interrupted:
            interrupted = true
            return []

        case .thinkingStart, .toolBlockStart, .controlResponse, .nested, .other:
            return []
        }
    }

    private mutating func finishStreaming() -> [Change] {
        var changes: [Change] = []
        for (_, i) in streaming {
            if case .assistant(let id, let text, true) = items[i] {
                items[i] = .assistant(id: id, text: text, streaming: false)
                changes.append(.updated(i))
            }
        }
        streaming.removeAll()
        return changes
    }

    /// A tool still marked running when the turn ends never got a result.
    private mutating func failRunningTools(as status: ToolCard.Status) -> [Change] {
        var changes: [Change] = []
        for i in items.indices {
            if case .tool(var card) = items[i], card.status == .running {
                card.status = status
                items[i] = .tool(card)
                changes.append(.updated(i))
            }
        }
        return changes
    }

    private static func describe(subtype: String) -> String {
        switch subtype {
        case "error_max_turns": return "Stopped: the turn limit was reached."
        case "error_during_execution": return "The turn ended with an error."
        default: return "The turn failed (\(subtype))."
        }
    }
}

/// The short line shown on a collapsed tool card.
public enum ToolSummary {
    /// Input fields, in the order worth showing.
    private static let keys = ["file_path", "path", "notebook_path", "command", "pattern",
                               "query", "url", "description", "prompt", "skill", "name"]

    public static func make(name: String, input: JSONValue) -> String {
        for k in keys {
            if let v = input[k]?.stringValue, !v.isEmpty { return oneLine(v) }
        }
        if case .object(let pairs) = input {
            for p in pairs {
                if let v = p.value.stringValue, !v.isEmpty { return oneLine(v) }
            }
        }
        return ""
    }

    private static func oneLine(_ s: String) -> String {
        let first = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let more = s.contains("\n") ? " …" : ""
        return (first.count > 160 ? String(first.prefix(160)) + "…" : first) + more
    }
}
