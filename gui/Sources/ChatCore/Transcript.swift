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
    /// Set when this is an Agent (Task) call: what the subagent is doing.
    public var agent: AgentRun?

    public init(id: String, name: String, summary: String, input: JSONValue,
                result: String?, status: Status, agent: AgentRun? = nil) {
        self.id = id; self.name = name; self.summary = summary; self.input = input
        self.result = result; self.status = status; self.agent = agent
    }

    /// Still going as far as the user is concerned: a background agent's tool
    /// call returns at once, long before the agent is done.
    public var isBusy: Bool {
        if let a = agent, a.background, !a.finished { return status != .failed && status != .denied }
        return status == .running
    }
}

/// An agent or background command, for the list of who is working.
public struct RunningTask: Equatable {
    public enum Kind { case agent, command }
    public enum Status { case running, completed, failed, stopped }
    public var id: String
    /// The tool call that started it; its card in the conversation, if it has one.
    public var toolUseID: String
    public var kind: Kind
    public var title: String
    public var type: String
    public var background: Bool
    public var parent: String?
    public var status: Status = .running
    public var lastTool: String?
    public var toolUses = 0
    public var tokens = 0
    public var durationMS = 0
    public var summary = ""

    init(_ t: TaskInfo) {
        id = t.id; toolUseID = t.toolUseID; kind = t.isAgent ? .agent : .command
        title = t.title; type = t.type; background = t.background; parent = t.parent
    }

    /// Worth a line in the list: every agent, and commands left running.
    public var isListed: Bool { kind == .agent || background }
}

/// One tool a subagent used.
public struct AgentStep: Equatable {
    public var id: String
    public var name: String
    public var summary: String
    public var status: ToolCard.Status
}

/// A subagent started by the Agent (or Task) tool.
public struct AgentRun: Equatable {
    public var type: String
    public var title: String
    public var prompt: String
    public var background: Bool
    /// The latest tools it used; older ones are dropped past `maxSteps`.
    public var steps: [AgentStep] = []
    public var droppedSteps = 0
    /// The last thing it said.
    public var lastText = ""
    public var toolUses = 0
    public var tokens = 0
    public var durationMS = 0
    public var finished = false
    public var failed = false
    /// What it reported back when it ran in the background.
    public var report: String?

    public static let maxSteps = 60
    public static let toolNames: Set<String> = ["Agent", "Task"]

    mutating func take(_ p: AgentProgress) {
        toolUses = max(toolUses, p.toolUses)
        tokens = max(tokens, p.tokens)
        durationMS = max(durationMS, p.durationMS)
    }

    init?(name: String, input: JSONValue) {
        guard Self.toolNames.contains(name) else { return nil }
        type = input["subagent_type"]?.stringValue ?? ""
        title = input["description"]?.stringValue ?? ""
        prompt = input["prompt"]?.stringValue ?? ""
        background = input["run_in_background"]?.boolValue ?? false
    }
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
    /// Every task Claude Code has announced and not yet been cleared.
    private var allTasks: [RunningTask] = []
    /// Goes up whenever `tasks` may have changed.
    public private(set) var tasksVersion = 0
    /// Agents and background commands, oldest first.
    public var tasks: [RunningTask] { allTasks.filter(\.isListed) }
    /// Tools refused by the permission settings in the last turn.
    public private(set) var lastDeniedTools: [String] = []

    private var currentMessageID = ""
    private var interrupted = false
    /// Whether this turn has put anything on screen yet. A slash command can
    /// answer with nothing but the text of its result line.
    private var turnSpoke = false
    /// Streaming text items by "<message id>:<block index>".
    private var streaming: [String: Int] = [:]
    private var counter = 0

    public init() {}

    private mutating func nextID(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)-\(counter)"
    }

    private mutating func append(_ item: ChatItem) -> Change {
        if case .user = item { turnSpoke = false } else { turnSpoke = true }
        items.append(item)
        return .appended(items.count - 1)
    }

    // MARK: - local additions

    @discardableResult
    public mutating func addUser(_ text: String) -> Change {
        turnActive = true
        interrupted = false
        lastDeniedTools = []
        // a new request starts a clean list, unless something is still going
        if !allTasks.contains(where: { $0.status == .running && $0.isListed }), !allTasks.isEmpty {
            allTasks = []
            tasksVersion += 1
        }
        // Shift-Return used to put U+2028 in messages; old logs still hold it
        let text = text.replacingOccurrences(of: "\u{2028}", with: "\n")
                       .replacingOccurrences(of: "\u{2029}", with: "\n")
        return append(.user(id: nextID("u"), text: text))
    }

    /// A reply written by the app, not Claude: what a slash command Claude
    /// Code can't run here shows instead. Not in the log, as in the terminal.
    @discardableResult
    public mutating func addReply(_ text: String) -> Change {
        append(.assistant(id: nextID("a"), text: text, streaming: false))
    }

    /// The conversation as markdown, for /export.
    public var markdown: String {
        items.compactMap { item -> String? in
            switch item {
            case .user(_, let text): return "**You:** " + text
            case .assistant(_, let text, _): return text
            case .tool(let c): return "> \(c.name): \(c.summary)"
            case .shell(let c): return "```\n$ \(c.command)\n\(c.output)\n```"
            case .notice(_, let text, _): return "_\(text)_"
            case .prompt: return nil
            }
        }.joined(separator: "\n\n") + "\n"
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

    /// Change the subagent whose Agent call has this id, or (for an agent
    /// started by another agent) the one that has this id among its steps.
    private mutating func updateAgent(_ toolUseID: String,
                                      _ body: (inout AgentRun) -> Void) -> [Change] {
        let i = items.lastIndex { $0.id == toolUseID } ?? items.lastIndex {
            if case .tool(let c) = $0 { return c.agent?.steps.contains { $0.id == toolUseID } == true }
            return false
        }
        guard let i, case .tool(var card) = items[i], var run = card.agent else { return [] }
        let before = run
        body(&run)
        guard run != before else { return [] }
        card.agent = run
        items[i] = .tool(card)
        return [.updated(i)]
    }

    private mutating func updateTask(_ id: String, _ body: (inout RunningTask) -> Void) {
        guard !id.isEmpty, let i = allTasks.firstIndex(where: { $0.id == id }) else { return }
        let before = allTasks[i]
        body(&allTasks[i])
        if allTasks[i] != before { tasksVersion += 1 }
    }

    /// Ordinary commands are not listed; forget them once they end.
    private mutating func dropUnlistedFinished() {
        allTasks.removeAll { !$0.isListed && $0.status != .running }
    }

    private mutating func finishBackgroundAgents() -> [Change] {
        var changes: [Change] = []
        for i in items.indices {
            guard case .tool(var card) = items[i], let a = card.agent, a.background,
                  !a.finished else { continue }
            card.agent?.finished = true
            items[i] = .tool(card)
            changes.append(.updated(i))
        }
        return changes
    }

    /// A turn Claude Code started by itself, such as when a background agent
    /// reports back.
    public mutating func beginTurn() {
        turnActive = true
        turnSpoke = false
        interrupted = false
    }

    /// The turn is over without a result line: the process died or was stopped.
    public mutating func endTurn() -> [Change] {
        turnActive = false
        // Claude Code itself is gone, and its agents with it
        for i in allTasks.indices where allTasks[i].status == .running {
            allTasks[i].status = .stopped
        }
        tasksVersion += 1
        return finishStreaming() + failRunningTools(as: .failed) + expirePrompts()
            + finishBackgroundAgents()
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
                    if let hint = Self.terminalOnlyHint(full) { changes.append(addNotice(hint)) }
                case .toolUse(let id, let name, let input):
                    guard !items.contains(where: { $0.id == id }) else { continue }
                    let agent = AgentRun(name: name, input: input)
                    changes.append(append(.tool(ToolCard(
                        id: id, name: name,
                        summary: agent?.title ?? ToolSummary.make(name: name, input: input),
                        input: input, result: nil, status: .running, agent: agent))))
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
                // a foreground agent is done when its tool call returns
                if card.agent?.background == false { card.agent?.finished = true }
                if r.isError { card.agent?.finished = true; card.agent?.failed = true }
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
            } else if !turnSpoke {
                // a command such as /cost answers only here
                let text = Self.commandOutput(r.text)
                if !text.isEmpty {
                    changes.append(append(.assistant(id: nextID("a"), text: text, streaming: false)))
                }
            }
            return changes

        case .conversationReset:
            // /clear: Claude Code starts a new session, so the screen starts
            // over too, as it does in the terminal (the log keeps the old lines)
            if !allTasks.isEmpty { allTasks = []; tasksVersion += 1 }
            items = []
            streaming = [:]
            lastDeniedTools = []
            return [addNotice("Conversation cleared. Claude starts fresh from here.")]

        case .compacted(let before, let after):
            var text = "Conversation compacted."
            if let before, let after, before > 0 {
                text = "Conversation compacted: \(Self.tokens(before)) → \(Self.tokens(after)) tokens."
            }
            return [addNotice(text)]

        case .interrupted:
            interrupted = true
            return []

        case .agentBlocks(let parent, let blocks):
            return updateAgent(parent) { run in
                for block in blocks {
                    switch block {
                    case .text(let t):
                        let said = t.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !said.isEmpty { run.lastText = said }
                    case .toolUse(let id, let name, let input):
                        guard !run.steps.contains(where: { $0.id == id }) else { continue }
                        run.steps.append(AgentStep(
                            id: id, name: name,
                            summary: ToolSummary.make(name: name, input: input),
                            status: .running))
                        if run.steps.count > AgentRun.maxSteps {
                            run.steps.removeFirst()
                            run.droppedSteps += 1
                        }
                        run.toolUses = max(run.toolUses, run.steps.count + run.droppedSteps)
                    case .thinking:
                        break
                    }
                }
            }

        case .agentResults(let parent, let results):
            return updateAgent(parent) { run in
                for r in results {
                    guard let i = run.steps.lastIndex(where: { $0.id == r.toolUseID }) else { continue }
                    run.steps[i].status = r.isError ? .failed : .done
                }
            }

        case .agentProgress(let p):
            updateTask(p.taskID) {
                $0.toolUses = max($0.toolUses, p.toolUses)
                $0.tokens = max($0.tokens, p.tokens)
                $0.durationMS = max($0.durationMS, p.durationMS)
                if let tool = p.lastTool { $0.lastTool = tool }
            }
            return updateAgent(p.toolUseID) { $0.take(p) }

        case .taskStarted(let info):
            guard !allTasks.contains(where: { $0.id == info.id }) else { return [] }
            allTasks.append(RunningTask(info))
            // a long chat runs hundreds of commands; keep what is still of use
            if allTasks.count > 300, let old = allTasks.firstIndex(where: { $0.status != .running }) {
                allTasks.remove(at: old)
            }
            tasksVersion += 1
            return []

        case .taskUpdated(let id, let status, let background):
            updateTask(id) {
                if let background { $0.background = background }
                switch status {
                case "completed": $0.status = .completed
                case "failed": $0.status = .failed
                case "killed", "stopped": $0.status = .stopped
                default: break
                }
            }
            dropUnlistedFinished()
            return []

        case .agentFinished(let task, let id, let status, let summary, let progress):
            updateTask(task) {
                if let p = progress {
                    $0.toolUses = max($0.toolUses, p.toolUses)
                    $0.tokens = max($0.tokens, p.tokens)
                    $0.durationMS = max($0.durationMS, p.durationMS)
                }
                // an earlier "killed" says more than the notification's "stopped"
                if $0.status == .running {
                    $0.status = status == "completed" ? .completed
                              : (status == "failed" ? .failed : .stopped)
                }
                $0.summary = summary
            }
            dropUnlistedFinished()
            return updateAgent(id) { run in
                if let progress { run.take(progress) }
                run.finished = true
                run.failed = status != "completed"
                if !summary.isEmpty { run.report = summary }
                for i in run.steps.indices where run.steps[i].status == .running {
                    run.steps[i].status = run.failed ? .failed : .done
                }
            }

        case .backgroundTasks(let list):
            // the full list of what is still going in the background: anything
            // of ours missing from it has ended, anything new to us is added
            let ids = Set(list.map(\.id))
            for i in allTasks.indices where allTasks[i].background
                && allTasks[i].status == .running && !ids.contains(allTasks[i].id) {
                allTasks[i].status = .completed
            }
            for info in list where !allTasks.contains(where: { $0.id == info.id }) {
                allTasks.append(RunningTask(info))
            }
            tasksVersion += 1
            return list.isEmpty ? finishBackgroundAgents() : []

        case .thinkingStart, .toolBlockStart, .controlResponse, .nested, .other:
            return []
        }
    }

    private static func tokens(_ n: Int) -> String {
        n >= 1000 ? "\(Int((Double(n) / 1000).rounded()))k" : "\(n)"
    }

    /// The text of a result line, without the tags Claude Code wraps local
    /// command output in.
    static func commandOutput(_ text: String) -> String {
        var t = text
        for tag in ["local-command-stdout", "local-command-stderr"] {
            t = t.replacingOccurrences(of: "<\(tag)>", with: "")
                 .replacingOccurrences(of: "</\(tag)>", with: "")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude Code's answer to a command that needs its own full-screen
    /// interface, which a chat doesn't have.
    static func terminalOnlyHint(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("/"), t.hasSuffix("isn't available in this environment.") else { return nil }
        return "This command only works in Claude Code's own terminal screen. Open Terminal and run claude there to use it."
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
        // only the start matters, and the whole can be a file's worth of text
        let head = s.prefix(600).drop(while: \.isNewline)
        let first = head.prefix(while: { !$0.isNewline })
        let more = s.utf8.contains(0x0A) ? " …" : ""
        return (first.count > 160 ? String(first.prefix(160)) + "…" : String(first)) + more
    }
}
